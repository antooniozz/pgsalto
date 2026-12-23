# Una imagen con los binarios de dos versiones, para poder ejecutar pg_upgrade. La construye banco.py.
ARG A
FROM postgres:${A}
ARG DE
# El origen de paquetes de PGDG ya viene configurado. contrib va incluido en postgresql-NN.
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends postgresql-${DE} \
 && rm -rf /var/lib/apt/lists/*
RUN install -d -o postgres -g postgres /banco
WORKDIR /banco
