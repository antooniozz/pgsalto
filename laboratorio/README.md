# Laboratorio

Aquí se suben de versión bases de prueba con `pg_upgrade` para comparar lo que pasa de verdad con lo que dice pgsalto. Necesitas Docker y las dependencias de pgsalto.

```shell
python laboratorio/banco.py --de 14 --a 19 --json salida.json
```

Lee `vNN/bd.sql` y `vNN/casos.yaml`, con `NN` igual a `--de`. Para usar otra carpeta, añade `--laboratorio CARPETA`. En `laboratorio/examen` hay otras cuatro bases (13, 15, 16 y 17), escritas sin conocer las reglas para medir el acierto a ciegas.

## Qué hace

1. Crea la base en la versión antigua y ejecuta los casos dos veces, para apartar los que cambian solos.
2. Pasa `pgsalto analizar`.
3. Ejecuta `pg_upgrade --check` y después `pg_upgrade`.
4. Si se niega, hace un volcado y restauración. Además, quita de una copia lo que lo impide y repite, hasta tener todos los motivos.
5. Repite los casos en la versión nueva y cruza los resultados.

Cada par de versiones tiene su imagen, `pgsalto-banco:NN-MM`. La primera ejecución la construye. El contenedor se borra siempre al terminar.

## Cómo leer el resultado

| Apartado | Significado |
|---|---|
| Perdidos | Cambia de verdad y pgsalto no dice nada de ese objeto |
| Falsas alarmas | Caso sano, con resultado idéntico y un hallazgo alto o medio |
| Desacuerdos | `casos.yaml` dice una cosa y la subida real otra |
| Sin comprobar | Sin `ejecutar`, o con un resultado distinto en cada ejecución |

Devuelve 0 aunque haya perdidos o desacuerdos. Devuelve 2 si falla el propio banco.

## Límites

- Un hallazgo cuenta como acierto si nombra el objeto, aunque avise de otra cosa.
- Los motivos marcados como `restauración` se deducen del volcado: `pg_upgrade` se habría parado antes en otro.
- Usa `fsync = off`, `wal_level = logical` y `max_prepared_transactions = 10`. El resto es la configuración de fábrica.
- Solo están las extensiones de contrib, y no ejecuta `ALTER EXTENSION ... UPDATE` después de `pg_upgrade`: siguen en su versión antigua.
