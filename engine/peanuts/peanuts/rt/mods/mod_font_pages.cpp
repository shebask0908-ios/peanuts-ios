// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Paged game-font atlases (runtime 17): the on-demand page loader and its bounded LRU. See
// mod_font_pages.h.

#include <algorithm>
#include <chrono> // r126 (05-7): std::chrono below
#include <memory> // r126 (05-7): std::shared_ptr/make_shared below
#include <mutex> // r126 (05-7): std::scoped_lock/unique_lock below
#include <stop_token> // r126 (05-7): std::stop_token below
#include <thread> // r126 (05-7): std::jthread below
#include <utility>
#include <vector> // r152 (05-8): direct, not via transitive headers
#include <stddef.h> // r130 (05-4): size_t below, not via transitive headers

#include "common/logging.h"
#include "core/mods/mod_font_pages.h"

namespace Core::Mods {

FontPages::FontPages(Loader loader_, size_t budget_, bool synchronous_, s64 protect_ms)
    : loader{std::move(loader_)}, budget{budget_}, synchronous{synchronous_},
      protect{std::max<s64>(0, protect_ms)} {}

FontPages::~FontPages() {
    Shutdown();
}

void FontPages::Shutdown() {
    std::jthread stopping;
    {
        std::scoped_lock lock{mutex};
        stopped = true;
        queue.clear();
        queued.clear();
        stopping = std::move(worker);
    }
    if (stopping.joinable()) {
        stopping.request_stop();
        cv.notify_all();
        stopping.join();
    }
    std::scoped_lock lock{loader_mutex};
    loader = nullptr;
}

std::shared_ptr<const Image> FontPages::Get(u32 page) {
    if (page >= MaxPages) {
        return nullptr;
    }
    {
        std::scoped_lock lock{mutex};
        if (const auto it = pages.find(page); it != pages.end()) {
            it->second.used = Clock::now();
            // r171 (05-10): splice también si ya era la primera
            // (la página del glifo en curso, por glifo).
            if (it->second.lru != lru.begin()) {
                lru.splice(lru.begin(), lru, it->second.lru);
            }
            return it->second.image;
        }
        if (const auto f = failures.find(page); f != failures.end()) {
            if (f->second.attempts >= MaxAttempts ||
                Clock::now() - f->second.at < std::chrono::milliseconds{RetryMs}) {
                return nullptr;
            }
        }
        if (stopped) {
            return nullptr;
        }
        if (!synchronous) {
            if (queued.insert(page).second) {
                // r85: a failed queue/thread allocation left the page in `queued`
                // forever (never retried) and threw into the drawing caller.
                try {
                    queue.push_back(page);
                    if (!worker.joinable()) {
                        worker = std::jthread([this](std::stop_token stop) { WorkerMain(stop); });
                    }
                } catch (...) {
                    queued.erase(page);
                    std::erase(queue, page);
                    return nullptr;
                }
                cv.notify_one();
            }
            return nullptr;
        }
    }
    Load(page);
    std::scoped_lock lock{mutex};
    const auto it = pages.find(page);
    return it == pages.end() ? nullptr : it->second.image;
}

void FontPages::Load(u32 page) {
    Image image;
    bool ok = false;
    try {
        std::scoped_lock lock{loader_mutex};
        // r85: Image::Valid() does not check pixels against w*h; a short page
        // was cached and later indexed as a full atlas.
        ok = loader && loader(page, image) && image.Valid() &&
             image.pixels.size() >= static_cast<size_t>(image.w) * image.h;
    } catch (...) {
        ok = false;
    }
    // r144 (05-2): a page larger than the whole budget can never
    // insert, but Insert's refusal was read as "no room right
    // now": attempts never grew, so the oversized page was
    // reloaded (and re-logged) after every RetryMs forever. It is
    // a load failure like any other; the budget never changes.
    if (ok && image.pixels.size() > budget / sizeof(u32)) {
        ok = false;
    }
    bool inserted = false;
    if (ok) {
        try {
            inserted = Insert(page, std::move(image));
        } catch (...) { // r85: an allocation failure in Insert killed the worker
            inserted = false;
            ok = false;
        }
    }
    if (inserted) {
        loads.fetch_add(1);
        landed = true;
        std::scoped_lock lock{mutex};
        failures.erase(page);
        return;
    }
    std::scoped_lock lock{mutex};
    auto& failure = failures[page];
    failure.at = Clock::now();
    if (!ok) {
        ++failure.attempts; // a refusal (no room right now) is not counted against the page
        if (failure.attempts == MaxAttempts) {
            LOG_WARNING(Core, "DSMod: font page {} could not be loaded; giving up", page);
        }
    }
}

bool FontPages::Insert(u32 page, Image&& image) {
    const size_t bytes = image.pixels.size() * sizeof(u32);
    std::scoped_lock lock{mutex};
    if (pages.contains(page)) {
        return true;
    }
    if (bytes > budget) {
        refusals.fetch_add(1);
        LOG_WARNING(Core, "DSMod: font page {} ({} bytes) is larger than the page budget ({})",
                    page, bytes, budget);
        return false;
    }
    // Evict from the least recently used end, never a page drawn within ProtectMs: that one is
    // on screen now, and evicting it would only queue it again.
    const auto now = Clock::now();
    size_t evictable = 0;
    // r152 (05-8): the eviction loop below re-walked the same
    // LRU tail and re-hashed pages.at(victim) for every victim
    // the scan had just judged. Collect the victims (with
    // their bytes) in the scan; same set, same order.
    std::vector<std::pair<u32, size_t>> victims;
    for (auto it = lru.rbegin(); it != lru.rend() && bytes_resident - evictable + bytes > budget;
         ++it) {
        const Entry& e = pages.at(*it);
        if (now - e.used < protect) {
            break;
        }
        evictable += e.bytes;
        victims.emplace_back(*it, e.bytes);
    }
    if (bytes_resident - evictable + bytes > budget) {
        refusals.fetch_add(1);
        return false;
    }
    // r112 (05-2): the shared image was made after evicting and
    // pushing the LRU node; its bad_alloc (or emplace's) left a
    // page in lru with no entry, and the next Insert/Get hit
    // pages.at() on it. Make it first, roll the node back.
    auto shared = std::make_shared<const Image>(std::move(image));
    for (const auto& [victim, victim_bytes] : victims) {
        if (bytes_resident + bytes <= budget) {
            break;
        }
        lru.pop_back(); // victims are the LRU tail, oldest first
        bytes_resident -= victim_bytes;
        pages.erase(victim);
        evictions.fetch_add(1);
    }
    lru.push_front(page);
    Entry entry;
    entry.image = std::move(shared);
    entry.bytes = bytes;
    entry.used = now;
    entry.lru = lru.begin();
    try {
        pages.emplace(page, std::move(entry));
    } catch (...) {
        lru.pop_front();
        throw;
    }
    bytes_resident += bytes;
    return true;
}

void FontPages::WorkerMain(std::stop_token stop) {
    while (!stop.stop_requested()) {
        u32 page = 0;
        {
            std::unique_lock lock{mutex};
            cv.wait(lock, stop, [this] { return !queue.empty(); });
            if (stop.stop_requested()) {
                return;
            }
            page = queue.front();
            queue.pop_front();
        }
        try {
            Load(page);
        } catch (...) { // r85: nothing may escape the worker (std::terminate)
        }
        std::scoped_lock lock{mutex};
        queued.erase(page);
    }
}

size_t FontPages::ResidentBytes() const {
    std::scoped_lock lock{mutex};
    return bytes_resident;
}

size_t FontPages::ResidentPages() const {
    std::scoped_lock lock{mutex};
    return pages.size();
}

bool FontPages::Resident(u32 page) const {
    std::scoped_lock lock{mutex};
    return pages.contains(page);
}

} // namespace Core::Mods
