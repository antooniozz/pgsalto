# pgsalto

[![Pruebas](https://github.com/antooniozz/pgsalto/actions/workflows/pruebas.yml/badge.svg)](https://github.com/antooniozz/pgsalto/actions/workflows/pruebas.yml)

**Descubre qué se va a romper antes de subir de versión de PostgreSQL.**

pgsalto lee tu base de datos (funciones, procedimientos, triggers, vistas, índices, roles y configuración) y el código de tu proyecto. Te dice qué cambia entre tu versión y la de destino, en qué línea te afecta y cómo arreglarlo.

```text
ALTA   función tienda.borrar_cliente(p_id bigint):9
       Las claves RESTRICT dan el error 23001 en lugar de 23503
ALTA   app/Services/ClienteService.php:17
       Las claves RESTRICT dan el error 23001 en lugar de 23503
ALTA   función tienda.clave_busqueda(text)
       Funciones usadas en índices y vistas materializadas sin search_path
```

Con `--html` lo tienes en un informe para leerlo con calma o pasárselo al equipo:

![Informe del ejemplo: cada cambio con su gravedad, qué hacer y la línea afectada](docs/img/informe.png)

## Por qué

`pg_upgrade --check` comprueba si los servidores son compatibles, pero no revisa tu aplicación. PostgreSQL guarda el cuerpo de muchas funciones como texto, así que un procedimiento roto puede no fallar hasta que alguien lo ejecuta.

## Qué cubre

- **Cualquier salto entre la 13 y la 19.** De 14 a 18 aplica las reglas de la 15, 16, 17 y 18.
- **Las 122 incompatibilidades** de las secciones «Migration to Version N» de las notas oficiales, de la 14 a la 19. Además, cubre columnas, funciones y parámetros que desaparecen sin figurar en esa sección, sacados de comparar servidores reales. Hay detección automática para la mayoría. El resto sale en el informe como lista de revisión manual.
- **Código** SQL, PHP, Java, Kotlin, Python, JavaScript, TypeScript, Go, C#, XML, scripts y archivos de configuración.

## Probado con proyectos reales

Dos bases en PostgreSQL 16, contrastadas con un PostgreSQL 19 real:

| Proyecto | Funciones | Dejan de funcionar | Detectadas |
|---|---|---|---|
| [LedgerSMB](https://github.com/ledgersmb/LedgerSMB) | 490 | 0 | 0, sin falsas alarmas en ellas |
| Consultas de [pgwatch2](https://github.com/cybertec-postgresql/pgwatch2) convertidas en funciones | 57 | 6 | 6 |

En la primera pasada detectó 4 de las 6 de pgwatch2. Las otras dos usaban columnas eliminadas que las notas no listan como incompatibles. Por eso ahora el catálogo se contrasta con lo que desaparece de verdad entre servidores (`tests/desaparecidos.txt`). Es una muestra pequeña: no garantiza el mismo acierto en tu proyecto.

## Probarlo con el ejemplo

Necesitas Python 3.11 o posterior y Docker.

```shell
pip install -e .
docker compose up -d
pgsalto analizar --bd postgresql://postgres:ejemplo@127.0.0.1:55414/tienda --codigo ejemplo/laravel --a 18 --html informe.html
```

## Comandos

| Comando | Qué hace |
|---|---|
| `pgsalto analizar` | Analiza la base, el código o ambos |
| `pgsalto probar` | Carga tu esquema, sin datos, en la versión actual y en la de destino con Docker, y enseña los errores nuevos |
| `pgsalto estado` | Enseña cuánto falta |
| `pgsalto marcar` | Marca un hallazgo como ignorado, corregido o falso positivo |
| `pgsalto cambios` | Lista los cambios entre dos versiones |

Usa `PGSALTO_BD` y `PGSALTO_SEGUIMIENTO` para no escribir contraseñas en la línea de comandos.

### Seguimiento

Con `--seguimiento` guarda el progreso en PostgreSQL. Lo que desaparece en el siguiente análisis pasa a corregido, y si vuelve se reabre. Cada hallazgo conserva su identidad aunque el código cambie de línea.

### Integración continua

`--fallar-en alta` devuelve 1 si queda algo pendiente de esa gravedad.

## Seguridad

- La base analizada se abre en **solo lectura**.
- `probar` no copia datos, solo el esquema. Lo carga en dos contenedores temporales que borra al terminar.
- El informe incluye fragmentos de tu código y nombres de tus objetos. Revísalo antes de compartirlo.

## Añadir reglas

Cada versión es un archivo en `src/pgsalto/catalogo`:

```yaml
- id: PG17-PROGRESO-VACUUM
  titulo: Cambian columnas de pg_stat_progress_vacuum
  cambio: max_dead_tuples pasa a max_dead_tuple_bytes.
  arreglo: Cambia los nombres.
  gravedad: alta
  confianza: segura
  detectar:
    - patron: '\b(max_dead_tuples|num_dead_tuples)\b'
```

También puede detectar con `consulta` (SQL sobre la base) o `parametro` (configuración eliminada). Añade a `tests/casos.yaml` un texto que deba detectar y otro que no.

## Límites

- Analiza texto con un separador de código, comentarios y cadenas. No es un analizador completo de SQL.
- El SQL construido a trozos puede escaparse.
- No cubre extensiones de terceros ni cambios de rendimiento.
- `probar` encuentra lo que deja de existir o de compilar. No ve cambios de comportamiento, como un código de error distinto.
- No sustituye a probar la actualización con una copia de tus datos.

## Desarrollo

```shell
pip install -e '.[dev]'
pytest
```

Las pruebas con base de datos se activan con `PGSALTO_PRUEBA_BD` y `PGSALTO_PRUEBA_SEGUIMIENTO`. Los valores están en `.github/workflows/pruebas.yml`.
