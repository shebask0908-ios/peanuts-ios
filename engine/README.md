# Motor Peanuts Native para iOS — reunión de fuentes (Fase 0)

Objetivo: exactamente el original v0.2.3-1, pero para iOS. El motor no se
reescribe: se reúnen el núcleo portable de Peanuts con la mitad
Apple/Metal de nxnative, detrás del puente `puente/PeanutsMotor.h`.

## Estado veraz (tanda 4, 2026-12-27)

- **En `engine/` hoy solo vive el puente** (`puente/PeanutsMotor.h/.c`),
  escrito para este port, con un stub que declara «motor aún no
  enlazado» y no finge construir ni jugar.
- **La copia de código upstream a `engine/` está bloqueada**: una
  comprobación de seguridad de ejecución marcó el contenido clonado de
  `upstream/` y prohíbe copiarlo/moverlo o ejecutarlo hasta que
  Sebastián autorice expresamente ese paso concreto. Solo se ha leído
  en texto plano (listados y auditorías) para inventariar.
- El inventario exacto de qué se copiará, qué se excluye, destinos,
  licencias y conflictos de drift está en `manifests/` y en
  `../audit/motor-reunion.md`. Nada a medias se ha copiado.

## Estructura prevista cuando se autorice la copia

```
engine/
  puente/        PeanutsMotor.h/.c (frontera Swift<->motor, ya hecho)
  manifests/     inventario origen -> destino, exclusiones, licencias
  peanuts/       núcleo portable de Peanuts 0.2.3 (host, NVN interfaz,
                 tex, peanuts/* sin JNI, mods estáticos)
  apple/         mitad Apple/Metal de nxnative (Metal NVN, GL/VK guest,
                 front iOS, audio, cadena de shaders)
  perfiles/      referencia e índice de perfiles (ver decisión abajo)
  licencias/     textos de licencia y créditos copiados con el código
```

## Decisión: perfiles `games/<titleID>/` no se duplican

No se copian las 282 carpetas de perfiles a `engine/` ni al IPA:

- En el original los perfiles llegan al teléfono como datos firmados
  (build kits zip / kits `.pnk`) y se consumen como `profile.bin`
  (PNPR); duplicar el árbol en el repo iOS crearía una segunda fuente
  que derivaría de upstream en cada release.
- La app ya trae el catálogo generado (`ios/PeanutsIOS/catalogo.json`,
  282 juegos) para biblioteca y Acerca de › Juegos.
- Cuando se autorice la copia, `engine/perfiles/` guardará solo el
  índice/manifiesto (title ID, versión de kit esperada, digest) y la
  referencia a `upstream/peanuts-native/games/`; el perfil real de
  cada juego entrará por su kit, como en Android.

## Licencias y créditos

- Peanuts Native y pnk-crates: GPL-3.0. El resultado iOS que enlace ese
  código es GPL-3.0 como un todo; hay que publicar las fuentes del fork.
- nxnative: MIT (conservar aviso y créditos al copiar su mitad Apple).
- `engine/peanuts/coop/` trae su propio `LICENSE`: se conserva tal cual.
- Terceros vendored (libvpx, dav1d, zstd, mbedTLS, Ryujinx, SPIRV-Cross)
  conservan cada uno su licencia; se copian con el código, nunca se
  sustituyen por un resumen.
- Hoy no hay código upstream en `engine/`, así que tampoco hay textos de
  licencia copiados: este aviso no sustituye a esos textos.
