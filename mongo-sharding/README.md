# mongo-sharding

Стенд с шардированной MongoDB: 2 шарда, сервер конфигурации и роутер `mongos`.
Схема стенда — страница «1. Шардирование» в файле [`../schema.drawio`](../schema.drawio).

## Состав

| Сервис          | Роль                                         | Порт  |
|-----------------|----------------------------------------------|-------|
| `configSrv`     | сервер конфигурации (replica set `config_server`) | 27017 |
| `shard1`        | шард 1 (replica set `shard1`)                | 27018 |
| `shard2`        | шард 2 (replica set `shard2`)                | 27019 |
| `mongos_router` | роутер, точка входа для приложения           | 27020 |
| `pymongo_api`   | приложение `kazhem/pymongo_api:1.0.0`        | 8080  |

База данных — `somedb`, коллекция — `helloDoc`. Ключ шардирования — `{ name: "hashed" }`.

## Как запустить

Все команды выполняются из директории `mongo-sharding`.

1. Запустите сервисы:

   ```shell
   docker compose up -d
   ```

2. Инициализируйте шардирование и наполните базу данными:

   ```shell
   ./scripts/mongo-init.sh
   ```

   Скрипт выполняет шаги, описанные ниже, и в конце выводит количество документов. Скрипт можно запускать повторно: уже настроенные replica set и данные скрипт не меняет.

## Шаги инициализации шардирования

Скрипт `scripts/mongo-init.sh` выполняет эти шаги. Их можно выполнить и вручную.

1. Инициализируйте сервер конфигурации:

   ```shell
   docker compose exec -T configSrv mongosh --port 27017 --quiet <<EOF
   rs.initiate({
     _id: "config_server",
     configsvr: true,
     members: [{ _id: 0, host: "configSrv:27017" }]
   })
   EOF
   ```

2. Инициализируйте шарды:

   ```shell
   docker compose exec -T shard1 mongosh --port 27018 --quiet <<EOF
   rs.initiate({ _id: "shard1", members: [{ _id: 0, host: "shard1:27018" }] })
   EOF

   docker compose exec -T shard2 mongosh --port 27019 --quiet <<EOF
   rs.initiate({ _id: "shard2", members: [{ _id: 0, host: "shard2:27019" }] })
   EOF
   ```

3. Добавьте шарды в кластер и включите шардирование коллекции:

   ```shell
   docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
   sh.addShard("shard1/shard1:27018")
   sh.addShard("shard2/shard2:27019")
   sh.enableSharding("somedb")
   sh.shardCollection("somedb.helloDoc", { name: "hashed" })
   EOF
   ```

4. Наполните коллекцию данными:

   ```shell
   docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
   use somedb
   for (var i = 0; i < 1000; i++) db.helloDoc.insertOne({ age: i, name: "ly" + i })
   EOF
   ```

## Как проверить

1. Общее количество документов:

   ```shell
   docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
   use somedb
   db.helloDoc.countDocuments()
   EOF
   ```

2. Количество документов в каждом шарде:

   ```shell
   docker compose exec -T shard1 mongosh --port 27018 --quiet <<EOF
   use somedb
   db.helloDoc.countDocuments()
   EOF

   docker compose exec -T shard2 mongosh --port 27019 --quiet <<EOF
   use somedb
   db.helloDoc.countDocuments()
   EOF
   ```

3. Откройте http://localhost:8080. Приложение вернёт JSON:
   - `mongo_topology_type` — `Sharded`;
   - `collections.helloDoc.documents_count` — общее количество документов (`1000`);
   - `shards` — список шардов `shard1` и `shard2`.

   Количество документов в каждом шарде также видно через роутер:

   ```shell
   docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
   use somedb
   db.helloDoc.getShardDistribution()
   EOF
   ```

Документация API доступна по адресу http://localhost:8080/docs.

## Как остановить

```shell
docker compose down -v
```

Флаг `-v` удаляет тома с данными. После этого инициализацию нужно выполнить заново.
