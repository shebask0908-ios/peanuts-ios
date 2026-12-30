#!/usr/bin/env python3
# Regenera engine/peanuts/peanuts/profile/schema_stamp.h, el header que
# profile_rt.c incluye con #include "schema_stamp.h" (DM_PROFILE_SCHEMA_VERSION
# y DM_PROFILE_LAYOUT_SIZE).
#
# En el original esto lo genera, una vez por build genérico (no por título):
#   python3 engine/peanuts/profile/gen_runtime_profile.py schema-stamp <GEN>/schema_stamp.h
# (upstream/peanuts-native/app/host/CMakeLists.txt, nxhost_add_generic; también
# scripts/check-runtime-profile.sh). Esa copia no puede ejecutarse tal cual
# desde engine/: gen_runtime_profile.py importa games/game.py al arrancar
# (sys.path -> HERE.parent.parent.parent / 'games') y en engine/ no hay
# games/, así que muere con ModuleNotFoundError: No module named 'game'
# incluso para `schema`, que no necesita ningún perfil.
#
# Por eso esta herramienta replica la salida exacta sin importar game.py:
# lee las tablas SCALAR / PRESENCE / ARRAY_NAMES / LAYOUT de la copia de
# gen_runtime_profile.py que vive en engine/ (parseo con ast, sin ejecutar
# ese archivo) y aplica las mismas dos fórmulas del original:
#   schema_version() = crc32(','.join(sorted(KNOWN)) + '|' +
#                            '|'.join(f'{n}:{t}' for n, t in LAYOUT))
#   layout_size()    = tamaño total de dm_game_profile_t con alineación C
#                      natural (el original lo mide construyendo un
#                      profile.bin con su Packer; aquí se calcula desde
#                      LAYOUT con las mismas reglas de alineación del
#                      Packer: cada campo se alinea a su tamaño, una fila
#                      se redondea a su mayor alineación y el struct final
#                      también). Es independiente del título: todos los
#                      campos son de capacidad fija.
# El texto emitido es byte a byte el de schema_stamp_h() del original.
# Verificado contra el generador de upstream (diff sin diferencias) y con
# el _Static_assert(sizeof(dm_game_profile_t) == DM_PROFILE_LAYOUT_SIZE)
# de profile_rt.c al compilar en sintaxis. Ver engine/peanuts/SCHEMA_STAMP.md.
#
# Uso:
#   python3 tools/regenerar_schema_stamp.py            # (re)genera el header
#   python3 tools/regenerar_schema_stamp.py --check    # no escribe; sale 1 si
#                                                      # falta o está caducado
#   python3 tools/regenerar_schema_stamp.py --fuente <gen_runtime_profile.py> \
#                                           --salida <schema_stamp.h>
import argparse
import ast
import re
import sys
import zlib
from pathlib import Path

RAIZ = Path(__file__).resolve().parent.parent
FUENTE_DEFECTO = RAIZ / 'engine' / 'peanuts' / 'peanuts' / 'profile' / 'gen_runtime_profile.py'
SALIDA_DEFECTO = RAIZ / 'engine' / 'peanuts' / 'peanuts' / 'profile' / 'schema_stamp.h'


def evaluar(nodo):
    """Evalúa solo literales (str/int/tuplas/listas/dicts/sets y f-strings de
    constantes, como el f"char[{8}][32]" de LAYOUT). Nada más: si el original
    cambia de forma, esto falla en voz alta en vez de adivinar."""
    if isinstance(nodo, ast.Constant):
        return nodo.value
    if isinstance(nodo, ast.JoinedStr):
        return ''.join(str(evaluar(v)) for v in nodo.values)
    if isinstance(nodo, ast.FormattedValue):
        if nodo.conversion != -1 or nodo.format_spec is not None:
            raise SystemExit('regenerar_schema_stamp: f-string con formato no soportado')
        return evaluar(nodo.value)
    if isinstance(nodo, (ast.List, ast.Tuple)):
        valores = [evaluar(e) for e in nodo.elts]
        return valores if isinstance(nodo, ast.List) else tuple(valores)
    if isinstance(nodo, ast.Set):
        return {evaluar(e) for e in nodo.elts}
    if isinstance(nodo, ast.Dict):
        if any(k is None for k in nodo.keys):
            raise SystemExit('regenerar_schema_stamp: dict con ** en la fuente no soportado')
        return {evaluar(k): evaluar(v) for k, v in zip(nodo.keys, nodo.values)}
    raise SystemExit(f'regenerar_schema_stamp: literal no soportado en la fuente: {ast.dump(nodo)[:200]}')


def leer_tablas(fuente):
    # r111-5: la fuente se leia entera sin tope y un
    # archivo no UTF-8 o con sintaxis rota moria con
    # traceback en vez del mensaje de esta herramienta
    # (la clase de r110-3 en la salida).
    try:
        with open(fuente, 'rb') as _f:
            datos = _f.read((16 << 20) + 1)
    except OSError as e:
        raise SystemExit(f'regenerar_schema_stamp: no se '
                         f'pudo leer la fuente {fuente}: '
                         f'{e.strerror or e}')
    if len(datos) > 16 << 20:
        raise SystemExit(f'regenerar_schema_stamp: la fuente '
                         f'{fuente} pasa de 16 MiB; no es '
                         f'gen_runtime_profile.py')
    try:
        texto = datos.decode('utf-8')
    except UnicodeDecodeError as e:
        raise SystemExit(f'regenerar_schema_stamp: la fuente '
                         f'{fuente} no es UTF-8 valido: {e}')
    try:
        arbol = ast.parse(texto, filename=str(fuente))
    except (SyntaxError, ValueError, RecursionError,
            MemoryError) as e:
        raise SystemExit(f'regenerar_schema_stamp: la fuente '
                         f'{fuente} no parsea: {e}')
    # r118-5: los pases de alias caminan el AST entero
    # por iteracion (while cambio): una fuente de
    # 16 MiB con cadenas de alias era cuadratica y
    # colgaba la puerta. La real tiene miles de nodos;
    # tope holgado nombrado.
    if sum(1 for _ in ast.walk(arbol)) > 200000:
        raise SystemExit(f'regenerar_schema_stamp: la fuente '
                         f'{fuente} pasa de 200000 nodos AST; '
                         'no es gen_runtime_profile.py')
    tablas = {}
    for nodo in arbol.body:
        # Una tabla anotada o mutada (LAYOUT += [...], LAYOUT: x = ...)
        # se ignoraba y el stamp quedaba caducado sin decir nada.
        if isinstance(nodo, (ast.AnnAssign, ast.AugAssign)):
            destino = nodo.target
            if isinstance(destino, ast.Name) and destino.id in (
                    'SCALAR', 'PRESENCE', 'ARRAY_NAMES', 'LAYOUT'):
                raise SystemExit(f'regenerar_schema_stamp: tabla {destino.id} '
                                 f'no es una asignación simple en {fuente}')
        if isinstance(nodo, ast.Assign) and len(nodo.targets) == 1 \
                and isinstance(nodo.targets[0], ast.Name) \
                and nodo.targets[0].id in tablas:
            raise SystemExit(f'regenerar_schema_stamp: tabla repetida '
                             f'{nodo.targets[0].id} en {fuente}')
        if isinstance(nodo, ast.Assign) and len(nodo.targets) == 1 and isinstance(nodo.targets[0], ast.Name):
            nombre = nodo.targets[0].id
            if nombre in ('SCALAR', 'PRESENCE', 'ARRAY_NAMES', 'LAYOUT'):
                # r112-5: un set/dict con clave lista lanzaba
                # TypeError (traceback) en vez del mensaje de
                # esta herramienta, como la fuente rota r111-5.
                try:
                    tablas[nombre] = evaluar(nodo.value)
                except (TypeError, ValueError, RecursionError,
                        MemoryError) as e:
                    raise SystemExit(
                        'regenerar_schema_stamp: tabla '
                        f'{nombre} no evaluable en {fuente}: {e}')
    # Una mutación dentro de un if/for/función también cambia la
    # tabla al importar el original y el stamp salía caducado sin
    # decir nada: cualquier AugAssign/AnnAssign sobre una tabla, y
    # cualquier Assign que no sea el simple de arriba, es error.
    simples = {id(n) for n in arbol.body if isinstance(n, ast.Assign)}
    # Cualquier otro enlace del nombre de una tabla la cambia al
    # importar el original: tupla (LAYOUT, X = ...), for/with,
    # walrus, del, def/class/import con ese nombre, o mutación
    # por método/subíndice (LAYOUT.append(...), LAYOUT[0] = ...).
    destino_simple = {id(n.targets[0]) for n in arbol.body
                      if isinstance(n, ast.Assign)
                      and len(n.targets) == 1
                      and isinstance(n.targets[0], ast.Name)
                      and n.targets[0].id in tablas}
    tablas_nombres = ('SCALAR', 'PRESENCE', 'ARRAY_NAMES', 'LAYOUT')
    # Alias de una tabla (X = LAYOUT; X.append(...)): mutar el alias
    # muta la tabla al importar el original y el stamp salía caducado.
    alias = set()

    def nombres_destino(destino):
        if isinstance(destino, ast.Name):
            return {destino.id}
        if isinstance(destino, (ast.Tuple, ast.List)):
            return set().union(*(nombres_destino(e)
                                  for e in destino.elts)) \
                if destino.elts else set()
        if isinstance(destino, ast.Starred):
            return nombres_destino(destino.value)
        return set()

    def enlaces():
        # (nombres enlazados, nodo del que salen): asignación
        # simple o por tupla (X, = (LAYOUT,)), for (for X in
        # [LAYOUT]), with y walrus también enlazan un alias y
        # mutarlo mutaba la tabla sin que el stamp lo viera.
        # Solo nivel superior: dentro de una función, una variable
        # local que sale de una expresión con la tabla no es un
        # alias de la tabla (out = bytearray(...LAYOUT...) y luego
        # out[...] es lo normal del generador).
        for nodo in arbol.body:
            if isinstance(nodo, ast.Assign):
                for destino in nodo.targets:
                    yield nombres_destino(destino), nodo.value
            elif isinstance(nodo, ast.AnnAssign) and nodo.value:
                yield nombres_destino(nodo.target), nodo.value
            elif isinstance(nodo, (ast.For, ast.AsyncFor)):
                yield nombres_destino(nodo.target), nodo.iter
            elif isinstance(nodo, (ast.With, ast.AsyncWith)):
                for item in nodo.items:
                    if item.optional_vars:
                        yield (nombres_destino(item.optional_vars),
                               item.context_expr)
            elif isinstance(nodo, ast.Expr):
                for sub in ast.walk(nodo):
                    if isinstance(sub, ast.NamedExpr):
                        yield nombres_destino(sub.target), sub.value

    cambio = True
    while cambio:
        cambio = False
        for nombres, valor in enlaces():
            # Alias directo o por contenedor (CAJA = [LAYOUT];
            # CAJA[0].append(...)): mutar lo contenido muta la tabla.
            if any(isinstance(x, ast.Name)
                   and (x.id in tablas_nombres or x.id in alias)
                   for x in ast.walk(valor)):
                for nombre in nombres - alias - set(tablas_nombres):
                    alias.add(nombre)
                    cambio = True
    # Función propia que recibe la tabla: def mutar(x):
    # x.append(...); mutar(LAYOUT) mutaba sin nombrar la tabla
    # en la mutación y el stamp salía caducado. La fuente real
    # solo pasa tablas a set()/dict(); otra llamada propia con
    # una tabla (o un contenedor con ella) es error en voz alta.
    definidas = {n.name for n in ast.walk(arbol)
                 if isinstance(n, (ast.FunctionDef,
                                   ast.AsyncFunctionDef))}
    for n in ast.walk(arbol):
        if isinstance(n, ast.Assign) and isinstance(n.value, ast.Lambda):
            definidas.update(t.id for t in n.targets
                             if isinstance(t, ast.Name))
    # Una función importada que recibe la tabla muta igual que
    # una propia: from x import mutar; mutar(LAYOUT) y
    # import x; x.mutar(LAYOUT) escapaban a la regla de R11.
    importadas = set()
    modulos_importados = set()
    for n in ast.walk(arbol):
        if isinstance(n, ast.ImportFrom):
            importadas.update(a.asname or a.name for a in n.names)
        elif isinstance(n, ast.Import):
            modulos_importados.update(
                a.asname or a.name.split('.')[0] for a in n.names)
    # Alias por comprensión: [x.append(...) for x in [LAYOUT]]
    # muta la tabla sin nombrar ningún alias conocido.
    alias_comprension = set()
    for n in ast.walk(arbol):
        if isinstance(n, (ast.ListComp, ast.SetComp, ast.DictComp,
                          ast.GeneratorExp)):
            for gen in n.generators:
                if any(isinstance(x, ast.Name)
                       and (x.id in tablas_nombres or x.id in alias)
                       for x in ast.walk(gen.iter)):
                    alias_comprension |= nombres_destino(gen.target)
    # Alias por valor por defecto: def f(x=LAYOUT): x.append(...)
    # y lambda x=LAYOUT: ... mutan sin pasar la tabla al llamar.
    for nodo in ast.walk(arbol):
        if isinstance(nodo, (ast.FunctionDef, ast.AsyncFunctionDef,
                             ast.Lambda)):
            args = nodo.args
            pares = list(zip(reversed(args.args),
                             reversed(args.defaults)))
            pares += [(a, d) for a, d in zip(args.kwonlyargs,
                                             args.kw_defaults) if d]
            if args.vararg and args.defaults:
                pass
            for arg, defecto in pares:
                if any(isinstance(x, ast.Name)
                       and (x.id in tablas_nombres or x.id in alias)
                       for x in ast.walk(defecto)):
                    alias.add(arg.arg)
        # Alias en cuerpo de clase: class C: x = LAYOUT y luego
        # C.x.append(...) muta sin nombrar la tabla.
        if isinstance(nodo, ast.ClassDef):
            for sub in nodo.body:
                if isinstance(sub, ast.Assign) and any(
                        isinstance(x, ast.Name)
                        and (x.id in tablas_nombres or x.id in alias)
                        for x in ast.walk(sub.value)):
                    for destino in sub.targets:
                        alias |= nombres_destino(destino)
    # Alias local y retorno: def f(): x = LAYOUT; x.append(...)
    # y def f(): return LAYOUT; f().append(...) mutaban la tabla
    # sin pasarla como argumento ni enlazarla en el nivel superior.
    # Solo alias directo (la tabla, un contenedor con ella, un
    # subíndice/atributo suyo o la llamada que la devuelve): una
    # copia derivada (list(LAYOUT), bytearray(...)) no es alias.
    devuelven_tabla = set()

    def es_directo(valor):
        if isinstance(valor, ast.Name):
            return valor.id in tablas_nombres or valor.id in alias \
                or valor.id in alias_comprension
        if isinstance(valor, (ast.List, ast.Tuple, ast.Set)):
            return any(es_directo(e) for e in valor.elts)
        if isinstance(valor, ast.Dict):
            return any(es_directo(e) for e in
                       list(valor.keys) + list(valor.values) if e)
        if isinstance(valor, ast.Subscript):
            # [LAYOUT][0] sí; LAYOUT[0] es una fila, no la tabla
            # (for nombre, tipo in LAYOUT es leerla, no alias).
            return isinstance(valor.value,
                              (ast.List, ast.Tuple, ast.Dict)) \
                and es_directo(valor.value)
        if isinstance(valor, ast.Attribute):
            return valor.attr in alias
        if isinstance(valor, ast.IfExp):
            return es_directo(valor.body) or es_directo(valor.orelse)
        if isinstance(valor, ast.NamedExpr):
            return es_directo(valor.value)
        if isinstance(valor, ast.Call) \
                and isinstance(valor.func, ast.Name):
            return valor.func.id in devuelven_tabla
        return False

    cambio = True
    while cambio:
        cambio = False
        for nodo in ast.walk(arbol):
            if isinstance(nodo, (ast.FunctionDef,
                                 ast.AsyncFunctionDef)) \
                    and nodo.name not in devuelven_tabla and any(
                        isinstance(sub, ast.Return) and sub.value
                        and es_directo(sub.value)
                        for sub in ast.walk(nodo)):
                devuelven_tabla.add(nodo.name)
                cambio = True
            enlaces_locales = []
            if isinstance(nodo, ast.Assign):
                enlaces_locales = [(d, nodo.value)
                                   for d in nodo.targets]
            elif isinstance(nodo, ast.AnnAssign) and nodo.value:
                enlaces_locales = [(nodo.target, nodo.value)]
            elif isinstance(nodo, (ast.For, ast.AsyncFor)):
                # for x in [LAYOUT] enlaza la tabla; for fila in
                # LAYOUT enlaza una fila, no la tabla.
                if isinstance(nodo.iter, (ast.List, ast.Tuple,
                                          ast.Set, ast.Dict)):
                    enlaces_locales = [(nodo.target, nodo.iter)]
            elif isinstance(nodo, (ast.With, ast.AsyncWith)):
                enlaces_locales = [
                    (item.optional_vars, item.context_expr)
                    for item in nodo.items if item.optional_vars]
            elif isinstance(nodo, ast.NamedExpr):
                enlaces_locales = [(nodo.target, nodo.value)]
            elif isinstance(nodo, (ast.ListComp, ast.SetComp,
                                   ast.DictComp, ast.GeneratorExp)):
                enlaces_locales = [(gen.target, gen.iter)
                                   for gen in nodo.generators
                                   if isinstance(gen.iter,
                                                 (ast.List, ast.Tuple,
                                                  ast.Set, ast.Dict))]
            for destino, valor in enlaces_locales:
                if es_directo(valor):
                    for nombre in nombres_destino(destino) \
                            - alias - set(tablas_nombres):
                        alias.add(nombre)
                        cambio = True
    # Mutación sobre lo que devuelve una función que devuelve la
    # tabla: f().append(...) no nombra ningún alias.
    for nodo in ast.walk(arbol):
        if isinstance(nodo, ast.Call) \
                and isinstance(nodo.func, ast.Attribute) \
                and nodo.func.attr in (
                    'append', 'extend', 'insert', 'remove', 'pop',
                    'clear', 'sort', 'reverse', 'update', 'add',
                    'discard', 'setdefault', '__iadd__', '__isub__',
                    '__imul__', '__setitem__', '__delitem__') \
                and es_directo(nodo.func.value):
            raise SystemExit(
                'regenerar_schema_stamp: tabla mutada a través de '
                f'un alias local o una función que la devuelve '
                f'en {fuente}')
    for nodo in ast.walk(arbol):
        if isinstance(nodo, ast.Call) \
                and ((isinstance(nodo.func, ast.Name)
                      and nodo.func.id in definidas | importadas)
                     or (isinstance(nodo.func, ast.Attribute)
                         and isinstance(nodo.func.value, ast.Name)
                         and nodo.func.value.id
                         in modulos_importados)) \
                and any(isinstance(x, ast.Name)
                        and (x.id in tablas_nombres or x.id in alias)
                        for arg in list(nodo.args)
                        + [k.value for k in nodo.keywords]
                        for x in ast.walk(arg)):
            nombre_fn = getattr(nodo.func, 'id', None) \
                or getattr(nodo.func, 'attr', '')
            raise SystemExit(f'regenerar_schema_stamp: {nombre_fn}() '
                             f'recibe una tabla y puede mutarla en {fuente}')
        if isinstance(nodo, ast.AugAssign) \
                and isinstance(nodo.target, ast.Name) \
                and nodo.target.id in alias:
            raise SystemExit(f'regenerar_schema_stamp: tabla '
                             f'{nodo.target.id} mutada con += en {fuente}')
        if isinstance(nodo, ast.Name) and nodo.id in tablas_nombres \
                and isinstance(nodo.ctx, (ast.Store, ast.Del)) \
                and id(nodo) not in destino_simple:
            raise SystemExit(f'regenerar_schema_stamp: tabla {nodo.id} '
                             f'reasignada fuera de su asignación en {fuente}')
        if isinstance(nodo, (ast.FunctionDef, ast.AsyncFunctionDef,
                             ast.ClassDef)) \
                and nodo.name in tablas_nombres:
            raise SystemExit(f'regenerar_schema_stamp: {nodo.name} '
                             f'redefinida como función/clase en {fuente}')
        if isinstance(nodo, ast.alias) and (nodo.asname or nodo.name.split('.')[0]) in tablas_nombres:
            raise SystemExit(f'regenerar_schema_stamp: tabla importada '
                             f'con ese nombre en {fuente}')
        # Mutación disfrazada: getattr(LAYOUT, 'append')(...) y
        # operator.iadd(LAYOUT, ...) mutan igual que el método.
        if isinstance(nodo, ast.Call) and isinstance(nodo.func, ast.Name) \
                and nodo.func.id == 'getattr' and len(nodo.args) >= 2 \
                and isinstance(nodo.args[0], ast.Name) \
                and (nodo.args[0].id in tablas_nombres
                     or nodo.args[0].id in alias) \
                and isinstance(nodo.args[1], ast.Constant) \
                and nodo.args[1].value in (
                    'append', 'extend', 'insert', 'remove', 'pop',
                    'clear', 'sort', 'reverse', 'update', 'add',
                    'discard', 'setdefault', '__iadd__', '__isub__',
                    '__imul__', '__setitem__', '__delitem__'):
            raise SystemExit(f'regenerar_schema_stamp: tabla '
                             f'{nodo.args[0].id} mutada con getattr '
                             f'en {fuente}')
        # Mutación sin enlazar: list.append(LAYOUT, ...),
        # dict.update(SCALAR, ...), set.add(ARRAY_NAMES, ...).
        if isinstance(nodo, ast.Call) and isinstance(nodo.func, ast.Attribute) \
                and nodo.func.attr in (
                    'append', 'extend', 'insert', 'remove', 'pop',
                    'clear', 'sort', 'reverse', 'update', 'add',
                    'discard', 'setdefault', '__iadd__', '__isub__',
                    '__imul__', '__setitem__', '__delitem__') \
                and nodo.args and isinstance(nodo.args[0], ast.Name) \
                and (nodo.args[0].id in tablas_nombres
                     or nodo.args[0].id in alias):
            raise SystemExit(f'regenerar_schema_stamp: tabla '
                             f'{nodo.args[0].id} mutada con '
                             f'{nodo.func.attr} sin enlazar en {fuente}')
        # exec/eval/compile/globals/locals pueden mutar cualquier
        # tabla sin que el AST lo nombre, también como atributo
        # (builtins.eval(...)).
        if isinstance(nodo, ast.Call) and (
                (isinstance(nodo.func, ast.Name)
                 and nodo.func.id in ('exec', 'eval', 'compile',
                                      'globals', 'locals', 'vars'))
                or (isinstance(nodo.func, ast.Attribute)
                    and isinstance(nodo.func.value, ast.Name)
                    and nodo.func.value.id in ('builtins',
                                               '__builtins__')
                    and nodo.func.attr in ('exec', 'eval', 'compile',
                                           'globals', 'locals', 'vars'))):
            nombre = getattr(nodo.func, 'id', None) \
                or getattr(nodo.func, 'attr', '')
            raise SystemExit(f'regenerar_schema_stamp: {nombre}() '
                             f'en la fuente puede mutar las tablas '
                             f'sin que se vea: {fuente}')
        # getattr(list, 'append')(LAYOUT, ...) o
        # getattr(LAYOUT, nombre)(...) mutan igual que el
        # método sin ligar y no los veía ninguna regla.
        if isinstance(nodo, ast.Call) and isinstance(nodo.func, ast.Name) \
                and nodo.func.id == 'getattr' and len(nodo.args) >= 2 \
                and ((isinstance(nodo.args[0], ast.Name)
                      and (nodo.args[0].id in tablas_nombres
                           or nodo.args[0].id in alias))
                     or (isinstance(nodo.args[1], ast.Constant)
                         and nodo.args[1].value in (
                             'append', 'extend', 'insert', 'remove',
                             'pop', 'clear', 'sort', 'reverse',
                             'update', 'add', 'discard', 'setdefault',
                             '__iadd__', '__isub__', '__imul__',
                             '__setitem__', '__delitem__'))):
            raise SystemExit(f'regenerar_schema_stamp: getattr() '
                             f'que puede mutar una tabla en {fuente}')
        if isinstance(nodo, ast.Call) and isinstance(nodo.func, ast.Attribute) \
                and nodo.func.attr in ('iadd', 'isub', 'imul') \
                and nodo.args and isinstance(nodo.args[0], ast.Name) \
                and (nodo.args[0].id in tablas_nombres
                     or nodo.args[0].id in alias):
            raise SystemExit(f'regenerar_schema_stamp: tabla '
                             f'{nodo.args[0].id} mutada con '
                             f'operator.{nodo.func.attr} en {fuente}')
        if isinstance(nodo, ast.Call) and isinstance(nodo.func, ast.Attribute) \
                and nodo.func.attr in ('append', 'extend', 'insert',
                                       'remove', 'pop', 'clear', 'sort',
                                       'reverse', 'update', 'add',
                                       'discard', 'setdefault',
                                       '__iadd__', '__isub__', '__imul__',
                                       '__setitem__', '__delitem__'):
            raiz = nodo.func.value
            while isinstance(raiz, (ast.Subscript, ast.Attribute,
                                    ast.NamedExpr)):
                raiz = raiz.value
            # [LAYOUT][0].append(...), C.x.append(...) con x alias
            # de clase, next(iter([LAYOUT])).append(...): la raíz
            # no es un nombre pero la expresión contiene la tabla.
            contiene = any(
                (isinstance(x, ast.Name)
                 and (x.id in tablas_nombres or x.id in alias
                      or x.id in alias_comprension))
                or (isinstance(x, ast.Attribute)
                    and x.attr in alias)
                for x in ast.walk(nodo.func.value))
            if contiene or (isinstance(raiz, ast.Name)
                    and (raiz.id in tablas_nombres or raiz.id in alias
                         or raiz.id in alias_comprension)):
                raise SystemExit(f'regenerar_schema_stamp: tabla '
                                 f'{getattr(raiz, "id", "tabla")} mutada con '
                                 f'.{nodo.func.attr}() en {fuente}')
        if isinstance(nodo, (ast.Assign, ast.AnnAssign, ast.AugAssign,
                             ast.Delete)):
            destinos = nodo.targets if isinstance(
                nodo, (ast.Assign, ast.Delete)) else [nodo.target]
            for destino in destinos:
                raiz = destino
                while isinstance(raiz, (ast.Subscript, ast.Attribute)):
                    raiz = raiz.value
                if isinstance(raiz, ast.Name) \
                        and (raiz.id in tablas_nombres
                             or raiz.id in alias) \
                        and not isinstance(destino, ast.Name):
                    raise SystemExit(f'regenerar_schema_stamp: tabla '
                                     f'{raiz.id} mutada por subíndice/'
                                     f'atributo en {fuente}')
    for nodo in ast.walk(arbol):
        destino = getattr(nodo, 'target', None)
        if isinstance(nodo, (ast.AnnAssign, ast.AugAssign)) \
                and isinstance(destino, ast.Name) \
                and destino.id in ('SCALAR', 'PRESENCE', 'ARRAY_NAMES', 'LAYOUT') \
                and nodo not in arbol.body:
            raise SystemExit(f'regenerar_schema_stamp: tabla {destino.id} '
                             f'mutada fuera de su asignación en {fuente}')
        if isinstance(nodo, ast.Assign) and id(nodo) not in simples:
            for destino in nodo.targets:
                if isinstance(destino, ast.Name) and destino.id in (
                        'SCALAR', 'PRESENCE', 'ARRAY_NAMES', 'LAYOUT'):
                    raise SystemExit(
                        f'regenerar_schema_stamp: tabla {destino.id} '
                        f'reasignada fuera del nivel superior en {fuente}')
    faltan = {'SCALAR', 'PRESENCE', 'ARRAY_NAMES', 'LAYOUT'} - set(tablas)
    if faltan:
        raise SystemExit(f'regenerar_schema_stamp: faltan tablas en {fuente}: {sorted(faltan)}')
    # Tipos de verdad: una tabla que cambia de forma (LAYOUT dict,
    # SCALAR str) daba un stamp calculado sobre otra cosa en silencio.
    for nombre in ('SCALAR', 'PRESENCE', 'ARRAY_NAMES'):
        valor = tablas[nombre]
        if not isinstance(valor, (list, tuple, set, dict)) \
                or not all(isinstance(x, str) and x for x in valor):
            raise SystemExit(f'regenerar_schema_stamp: {nombre} no es '
                             f'una colección de nombres en {fuente}')
    layout = tablas['LAYOUT']
    if not isinstance(layout, (list, tuple)) or not layout or any(
            not isinstance(fila, (list, tuple)) or len(fila) != 2
            or not all(isinstance(x, str) and x for x in fila)
            for fila in layout):
        raise SystemExit(f'regenerar_schema_stamp: LAYOUT no es una '
                         f'lista de pares nombre/tipo en {fuente}')
    if len({n for n, _ in layout}) != len(layout):
        raise SystemExit(f'regenerar_schema_stamp: LAYOUT repite un '
                         f'campo en {fuente}')
    return tablas


def schema_version(tablas):
    conocidos = set(tablas['SCALAR']) | set(tablas['PRESENCE']) | set(tablas['ARRAY_NAMES'])
    texto = ','.join(sorted(conocidos)) + '|' + '|'.join(f'{n}:{t}' for n, t in tablas['LAYOUT'])
    return zlib.crc32(texto.encode()) & 0xffffffff


def alinear(offset, alineacion):
    return offset + ((-offset) % alineacion)


def tamano_alineacion(tipo):
    """(tamaño, alineación) de un tipo de LAYOUT, con las reglas del Packer
    del original / alineación C natural. Tipos vistos en LAYOUT:
    u32, u64, char[N], char[A][B], u64[N], row[N]:comp+comp+... donde cada
    comp es char[N], u32, u64, u64[N] o u64xK. Otro tipo = error, no un 0."""
    tipo = tipo.strip()
    # r118-5: tipo puede ser una cadena de MB en
    # LAYOUT y los errores lo volcaban entero con !r;
    # acotado a 80 en todos esos sitios.
    m = re.fullmatch(r'row\[(\d+)\]:(.+)', tipo)
    if m:
        # r112-5: una dimension de 5000 digitos reventaba
        # int() con ValueError (limite de conversion).
        if len(m[1]) > 9:
            raise SystemExit(f'regenerar_schema_stamp: row '
                             f'enorme en LAYOUT: {tipo[:40]!r}')
        if int(m[1]) == 0:
            raise SystemExit(f'regenerar_schema_stamp: row[0] en '
                             f'LAYOUT: {tipo[:80]!r}')
        fila_tam, fila_ali = tamano_alineacion_struct(m[2].split('+'))
        return alinear(fila_tam, fila_ali) * int(m[1]), fila_ali
    m = re.fullmatch(r'(u32|u64|char)((?:\[\d+\])*)', tipo)
    if m:
        base_tam, base_ali = {'u32': (4, 4), 'u64': (8, 8), 'char': (1, 1)}[m[1]]
        if m[1] == 'char' and not m[2]:
            raise SystemExit(f'regenerar_schema_stamp: char sin longitud en LAYOUT: {tipo[:80]!r}')
        cantidad = 1
        for dim in re.findall(r'\[(\d+)\]', m[2]):
            if len(dim) > 9:  # r112-5, como row[] arriba
                raise SystemExit(
                    'regenerar_schema_stamp: dimension '
                    f'enorme en LAYOUT: {tipo[:40]!r}')
            if int(dim) == 0:
                raise SystemExit(f'regenerar_schema_stamp: dimensión '
                                 f'cero en LAYOUT: {tipo[:80]!r}')
            cantidad *= int(dim)
        return base_tam * cantidad, base_ali
    m = re.fullmatch(r'u64x(\d+)', tipo)
    if m and len(m[1]) > 9:  # r112-5
        raise SystemExit(f'regenerar_schema_stamp: u64x '
                         f'enorme en LAYOUT: {tipo[:40]!r}')
    if m and int(m[1]) > 0:
        return 8 * int(m[1]), 8
    raise SystemExit(f'regenerar_schema_stamp: tipo de LAYOUT no soportado: {tipo[:80]!r} '
                     '(amplía tamano_alineacion() siguiendo el Packer del original)')


def tamano_alineacion_struct(tipos):
    offset, alineacion = 0, 1
    for tipo in tipos:
        tam, ali = tamano_alineacion(tipo)
        offset = alinear(offset, ali) + tam
        alineacion = max(alineacion, ali)
    return alinear(offset, alineacion), alineacion


def layout_size(tablas):
    total = tamano_alineacion_struct(
        [t for _, t in tablas['LAYOUT']])[0]
    # r117-6: sin tope, una dimension de 999999999 (o el
    # producto de varias) daba un DM_PROFILE_LAYOUT_SIZE
    # astronomico que viajaba a la cabecera y solo
    # moria en el _Static_assert de C, sin nombrar la
    # fila. El real son 8872 B; tope holgado 1 MiB.
    if total > (1 << 20):
        raise SystemExit(
            f'regenerar_schema_stamp: LAYOUT de {total} B '
            'pasa de 1 MiB; no es el perfil conocido')
    return total


def texto_header(tablas):
    # Byte a byte el schema_stamp_h() del original, cabecera incluida.
    return (f'// generated by engine/peanuts/profile/gen_runtime_profile.py schema-stamp. One per generic host build, not per title. Do not edit.\n'
            f'#pragma once\n#define DM_PROFILE_SCHEMA_VERSION {schema_version(tablas)}u\n'
            f'#define DM_PROFILE_LAYOUT_SIZE {layout_size(tablas)}\n')


def _leer_salida(ruta):
    # r110-3: la salida es una cabecera de ~200 B; leerla
    # entera sin tope y con UTF-8 estricto reventaba con
    # traceback (UnicodeDecodeError) en --check en vez de
    # decir «caducado», y un archivo enorme se cargaba
    # entero en memoria. None = no casa, a regenerar.
    try:
        with open(ruta, 'rb') as f:
            datos = f.read(65537)
    except OSError:
        return None
    if len(datos) > 65536:
        return None
    try:
        return datos.decode('utf-8')
    except UnicodeDecodeError:
        return None


def main():
    ap = argparse.ArgumentParser(description='Regenera schema_stamp.h (ver engine/peanuts/SCHEMA_STAMP.md)',
                                 allow_abbrev=False)
    ap.add_argument('--fuente', type=Path, default=FUENTE_DEFECTO,
                    help='gen_runtime_profile.py del que leer SCALAR/PRESENCE/ARRAY_NAMES/LAYOUT')
    ap.add_argument('--salida', type=Path, default=SALIDA_DEFECTO, help='schema_stamp.h a escribir')
    ap.add_argument('--check', action='store_true', help='no escribe; sale 1 si la salida falta o difiere')
    # Como los demas tools (r86): --che no abrevia --check
    # ni un flag repetido pisa al anterior en silencio.
    for _flag in ('--check', '--fuente', '--salida'):
        if sum(1 for a in sys.argv[1:]
               if a == _flag or a.startswith(_flag + '=')) > 1:
            ap.error(f'{_flag} repetido')
    if any(a in ('-h', '--help') for a in sys.argv[1:]) \
            and len(sys.argv) > 2:
        ap.error('--help con argumentos extra')
    args = ap.parse_args()

    if not args.fuente.is_file():
        raise SystemExit(f'regenerar_schema_stamp: no existe la fuente {args.fuente}')
    if args.salida.resolve() == args.fuente.resolve():
        raise SystemExit('regenerar_schema_stamp: la salida es la '
                         'fuente; no se sobrescribe el generador')
    tablas = leer_tablas(args.fuente)
    texto = texto_header(tablas)

    if args.check:
        # r117-5: --check seguia el symlink de la salida
        # y daba «al dia» con el enlace en engine/,
        # mientras el modo escritura lo rechaza
        # (r113-6): el estado final dependia del modo.
        if args.salida.is_symlink() or (
                args.salida.exists()
                and not args.salida.is_file()):
            print(f'schema_stamp.h no es un archivo '
                  f'regular: {args.salida}',
                  file=sys.stderr)
            return 1
        actual = _leer_salida(args.salida) if args.salida.is_file() else None
        if actual != texto:
            print(f'schema_stamp.h caducado o ausente: {args.salida}\n'
                  f'  esperado: DM_PROFILE_SCHEMA_VERSION {schema_version(tablas)}u, '
                  f'DM_PROFILE_LAYOUT_SIZE {layout_size(tablas)}\n'
                  f'  regenera con: python3 tools/regenerar_schema_stamp.py', file=sys.stderr)
            return 1
        print(f'schema_stamp.h al día: DM_PROFILE_SCHEMA_VERSION {schema_version(tablas)}u, '
              f'DM_PROFILE_LAYOUT_SIZE {layout_size(tablas)} ({args.salida})')
        return 0

    # Cerrojo como los demas tools (r88): era el unico que
    # escribia en engine/ sin el, y su .parcial fijo quedaba
    # huerfano ante cualquier fallo (extra en engine/ que
    # tumbaba preparar/ci_reunir hasta borrarlo a mano).
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from ci_reunir_motor import _bloquear
    _bloquear()
    import os
    # r113-6: una salida symlink con el contenido ya
    # correcto salia «sin cambios» y el enlace quedaba en
    # engine/ (los demas generadores lo rechazan); con
    # contenido distinto el replace lo quitaba, o sea el
    # estado final dependia del contenido.
    if args.salida.is_symlink() or (
            os.path.lexists(args.salida)
            and not args.salida.is_file()):
        raise SystemExit(f'regenerar_schema_stamp: la salida no es '
                         f'un archivo regular: {args.salida}')
    try:  # r113-7: mkdir/mkstemp/replace sin red
        args.salida.parent.mkdir(parents=True, exist_ok=True)
    except OSError as e:
        raise SystemExit(
            f'regenerar_schema_stamp: no se pudo crear '
            f'{args.salida.parent}: {e.strerror or e}')
    if args.salida.is_file() and _leer_salida(args.salida) == texto:
        print(f'schema_stamp.h sin cambios: DM_PROFILE_SCHEMA_VERSION {schema_version(tablas)}u, '
              f'DM_PROFILE_LAYOUT_SIZE {layout_size(tablas)} ({args.salida})')
    else:
        import tempfile
        try:
            fd, parcial = tempfile.mkstemp(
                dir=args.salida.parent,
                prefix=args.salida.name + '.',
                suffix='.parcial')
        except OSError as e:  # r113-7
            raise SystemExit(
                f'regenerar_schema_stamp: no se pudo '
                f'escribir {args.salida}: '
                f'{e.strerror or e}')
        try:
            os.chmod(parcial, 0o644)
            with os.fdopen(fd, 'w', encoding='utf-8', newline='\n') as f:
                f.write(texto)
                f.flush()
                os.fsync(f.fileno())
            os.replace(parcial, args.salida)
            _fd_dir = os.open(args.salida.parent,  # r112-6
                              os.O_RDONLY)
            try:
                os.fsync(_fd_dir)
            finally:
                os.close(_fd_dir)
        except OSError as e:  # r113-7: disco/permiso
            raise SystemExit(
                f'regenerar_schema_stamp: no se pudo '
                f'escribir {args.salida}: '
                f'{e.strerror or e}')
        finally:
            if os.path.lexists(parcial):
                os.unlink(parcial)
        print(f'schema_stamp.h generado: DM_PROFILE_SCHEMA_VERSION {schema_version(tablas)}u, '
              f'DM_PROFILE_LAYOUT_SIZE {layout_size(tablas)} ({args.salida})')
    return 0


if __name__ == '__main__':
    sys.exit(main())
