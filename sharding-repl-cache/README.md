# sharding-repl-cache

Стенд с шардированной MongoDB, репликацией и кешированием:
2 шарда, у каждого шарда 3 реплики, кеш запросов приложения в Redis.
Схема стенда — страница «3. Кеширование» в файле [`../schema.drawio`](../schema.drawio).

## Состав

| Сервис                           | Роль                                              | Порт  |
|----------------------------------|---------------------------------------------------|-------|
| `configSrv`                      | сервер конфигурации (replica set `config_server`) | 27017 |
| `shard1-1`, `shard1-2`, `shard1-3` | реплики шарда 1 (replica set `shard1`)          | 27018 |
| `shard2-1`, `shard2-2`, `shard2-3` | реплики шарда 2 (replica set `shard2`)          | 27019 |
| `mongos_router`                  | роутер, точка входа для приложения                | 27020 |
| `redis`                          | кеш запросов приложения                           | 6379  |
| `pymongo_api`                    | приложение `kazhem/pymongo_api:1.0.0`             | 8080  |

База данных — `somedb`, коллекция — `helloDoc`. Ключ шардирования — `{ name: "hashed" }`.

Приложение включает кеширование через переменную окружения `REDIS_URL: "redis://redis:6379"`.
Кеш работает для эндпоинта `/<collection_name>/users` и хранит ответ 60 секунд.

## Как запустить

Все команды выполняются из директории `sharding-repl-cache`.

1. Запустите сервисы:

   ```shell
   docker compose up -d
   ```

2. Настройте репликацию и шардирование, наполните базу данными:

   ```shell
   ./scripts/mongo-init.sh
   ```

   Скрипт выполняет шаги, описанные ниже. В конце скрипт выводит состояние реплик и количество документов на каждой реплике. Скрипт можно запускать повторно: уже настроенные replica set и данные скрипт не меняет.

## Шаги настройки репликации и шардирования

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

2. Настройте репликацию шарда 1. Команда выполняется на одной реплике и объединяет три реплики в replica set `shard1`:

   ```shell
   docker compose exec -T shard1-1 mongosh --port 27018 --quiet <<EOF
   rs.initiate({
     _id: "shard1",
     members: [
       { _id: 0, host: "shard1-1:27018", priority: 2 },
       { _id: 1, host: "shard1-2:27018" },
       { _id: 2, host: "shard1-3:27018" }
     ]
   })
   EOF
   ```

3. Настройте репликацию шарда 2:

   ```shell
   docker compose exec -T shard2-1 mongosh --port 27019 --quiet <<EOF
   rs.initiate({
     _id: "shard2",
     members: [
       { _id: 0, host: "shard2-1:27019", priority: 2 },
       { _id: 1, host: "shard2-2:27019" },
       { _id: 2, host: "shard2-3:27019" }
     ]
   })
   EOF
   ```

   `priority: 2` делает первую реплику предпочтительным PRIMARY.

4. Подождите 10–15 секунд, пока каждый replica set выберет PRIMARY. Проверьте состояние реплик:

   ```shell
   docker compose exec -T shard1-1 mongosh --port 27018 --quiet <<EOF
   rs.status().members.map(m => m.name + " " + m.stateStr)
   EOF
   ```

   Ожидаемый результат: одна реплика `PRIMARY`, две реплики `SECONDARY`.

5. Добавьте шарды в кластер и включите шардирование коллекции:

   ```shell
   docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
   sh.addShard("shard1/shard1-1:27018,shard1-2:27018,shard1-3:27018")
   sh.addShard("shard2/shard2-1:27019,shard2-2:27019,shard2-3:27019")
   sh.enableSharding("somedb")
   sh.shardCollection("somedb.helloDoc", { name: "hashed" })
   EOF
   ```

6. Наполните коллекцию данными:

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
   docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
   use somedb
   db.helloDoc.getShardDistribution()
   EOF
   ```

3. Количество реплик в шарде и их состояние:

   ```shell
   docker compose exec -T shard1-1 mongosh --port 27018 --quiet <<EOF
   rs.status().members.length
   rs.status().members.map(m => m.name + " " + m.stateStr)
   EOF
   ```

   Для шарда 2 используйте сервис `shard2-1` и порт `27019`.

4. Количество документов на отдельной реплике, например на SECONDARY `shard1-2`:

   ```shell
   docker compose exec -T shard1-2 mongosh --port 27018 --quiet <<EOF
   db.getMongo().setReadPref("primaryPreferred")
   use somedb
   db.helloDoc.countDocuments()
   EOF
   ```

   Количество документов на всех репликах шарда совпадает. Это подтверждает работу репликации.

5. Откройте http://localhost:8080. Приложение вернёт JSON:
   - `mongo_topology_type` — `Sharded`;
   - `collections.helloDoc.documents_count` — общее количество документов (`1000`);
   - `shards` — шарды и их реплики. Например, `"shard1": "shard1/shard1-1:27018,shard1-2:27018,shard1-3:27018"` — 3 реплики;
   - `cache_enabled` — `true`, кеш включён.

6. Проверьте кеширование. Вызовите эндпоинт `/helloDoc/users` несколько раз и замерьте время:

   ```shell
   for i in 1 2 3; do curl -s -o /dev/null -w "вызов $i: %{time_total} c\n" http://localhost:8080/helloDoc/users; done
   ```

   Пример результата:

   ```
   вызов 1: 1.019382 c
   вызов 2: 0.007877 c
   вызов 3: 0.006891 c
   ```

   Первый вызов идёт в MongoDB и занимает больше 1 секунды. Второй и следующие вызовы приложение берёт из Redis, они занимают меньше 100 мс.
   Через 60 секунд запись в кеше истекает, и следующий вызов снова идёт в MongoDB.

   Ключи кеша в Redis:

   ```shell
   docker compose exec -T redis redis-cli keys '*'
   ```

Документация API доступна по адресу http://localhost:8080/docs.

## Как остановить

```shell
docker compose down -v
```

Флаг `-v` удаляет тома с данными. После этого настройку нужно выполнить заново.
