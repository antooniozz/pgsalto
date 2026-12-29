# Cómo está hecho pgsalto

## Recorrido de un análisis

```mermaid
flowchart LR
  BD[(PostgreSQL)] --> B[base_datos.py<br>solo lectura]
  C[código del proyecto] --> K[codigo.py]
  B & K --> L[lexico.py<br>código, comentario o cadena]
  Y[catalogo/*.yaml<br>172 cambios] --> M[motor.py]
  L --> M
  M --> I[informe.py]
  M --> P[plan.py]
  M --> A[arreglar.py]
  M --> S[seguimiento.py]
```

1. `base_datos.py` saca la definición de funciones, vistas, índices, triggers y ajustes. `codigo.py` lee los archivos del proyecto.
2. `lexico.py` clasifica cada carácter: código, comentario o cadena. Así un comentario no da una falsa alarma y se conserva la línea exacta.
3. `motor.py` aplica las reglas de las versiones que se cruzan.
4. El resultado sale como informe, plan de subida, migraciones o seguimiento.

## Decisiones

| Decisión | Por qué |
|---|---|
| Las reglas son datos (YAML), no código | Añadir una versión de PostgreSQL es añadir un archivo. Al cargarlas se validan todas |
| Un separador de texto en lugar de un analizador de SQL | Tiene que leer SQL de siete versiones, y también el que va dentro de PHP, Java o Python |
| Cada hallazgo lleva su grado de confianza | Lo dudoso se enseña como dudoso, no como un error seguro |
| Lo que no se ha podido comprobar se dice | Un informe limpio por falta de permisos sería peor que no tener informe |
| `plan` y `arreglar` no ejecutan nada | Subir una base de producción lo decide una persona |
| El acierto se mide con `pg_upgrade` real y un examen a ciegas | Probar las reglas solo con los casos usados para escribirlas engaña |

## Seguridad

- **Funciones con trampa.** Quien pueda crear funciones en una base podría conseguir que un superusuario las ejecutara sin querer. La sesión fija
  `search_path` al catálogo del sistema para evitarlo.
- **Solo lectura**, con límite de tiempo por consulta y de espera por bloqueos, para no molestar a un servidor en marcha.
- **Contraseñas.** `tapar()` las quita de los fragmentos de los informes, y `arreglar` no crea migraciones de funciones que lleven una escrita. Se
  reconocen por el nombre que tienen al lado: una suelta, como en `pgp_sym_encrypt(x, 'clave')`, no se puede distinguir de otro texto.
- **`probar`** carga el esquema en contenedores temporales, sin puertos abiertos, que se borran al terminar.

## Pruebas

| Archivo | Qué comprueba |
|---|---|
| `test_reglas.py` y `casos.yaml` | Qué debe detectar cada regla y qué no |
| `test_plan.py`, `test_arreglar.py` | Los comandos del plan y las migraciones |
| `test_bd.py` | Lo mismo contra PostgreSQL de verdad. GitHub las pasa con cada cambio |
| `laboratorio/` | Subidas completas con `pg_upgrade`, a mano |
