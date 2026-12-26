# ![SQL-LLM](docs/images/sql-llm.png)

[Magyarul 🇭🇺](README.hu.md)

**I asked MariaDB to write itself a stored procedure. Then I asked it to run it. The answer was 42.**

I’m running a language model with 1.5 billion parameters **natively in SQL, right inside MariaDB**. SQL routines handle everything from tokenization and attention to picking the next token. No GPU, no Python, no separate model server.

It started with three questions.<br>
What if I ran a language model inside a database?<br>
What if I asked it to write SQL?<br>
**And what if the database could use that SQL to rewrite itself?**

**Hold my beer.**

With `SELECT llm(...)`, I could see the code the model would write. Then I wrote `run_prompt()` so MariaDB would execute whatever the model came up with, no questions asked. In a 1970s sci-fi movie, this is about when the first siren goes off.

## ![](docs/images/stripe.svg) SQL command reference

The demo creates two databases in MariaDB. `gguf` holds the language model and the SQL routines that run it. `shop` is a sample database for a fictional online store. You can ask questions about its customers and orders, see the SQL the model writes and check the results without importing any data of your own.

Replace `…` with your prompt. Variables starting with `@` belong to the current session.

| Command | Calls the model? | What it does |
|---|:---:|---|
| `SELECT status FROM gg_model;` | No | Look for `ready` before calling the model. |
| `SELECT llm('…');` | Yes | Returns the model’s answer as text. |
| `SET @sql = llm('…');` | Yes | Saves the answer. Use `SELECT @sql;` to review it. |
| `CALL run_generated(@sql);` | No | **Executes** the saved SQL without regenerating it. |
| `CALL run_prompt('…');` | Yes | **Immediately executes** the newly generated SQL. |
| `SELECT @llm_last_sql;` | No | Shows the raw model output from the last `run_prompt()` call. |
| `SELECT shop.db_schema();` | No | Lists tables and columns in `shop`. |
| `SELECT sql_prompt('…');` | No | Shows your question with the table and column names added. |
| `CALL generate_sql('…', @query);` | Yes | Saves the generated query in `@query`. Inspect it with `SELECT @query;`. |
| `CALL shop.run_select(@query);` | No | Checks the query and runs it against `shop` if allowed. |
| `CALL ask_db('…');` | Yes | Shows the generated SQL, then the results if the query passes validation. |

**`run_prompt()` and `run_generated()` execute SQL with your privileges.** Only `ask_db()` and `shop.run_select()` restrict execution to a limited set of `SELECT` queries.

## ![](docs/images/stripe.svg) From a sentence to a stored procedure

`SELECT llm(...)` gives you the code. `CALL run_prompt(...)` runs it immediately. In this example the model writes `double_number` and MariaDB creates it. From then on, you can double any integer without asking the model again.

> **Only try this in an isolated, disposable database.** `run_prompt()` executes the model’s SQL with your privileges, without filtering or asking for approval. A wrong answer can delete data.

Once the demo is running, enter these two statements at the MariaDB prompt. The second shows what the model wrote on the previous call.

~~~sql
CALL run_prompt('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
SELECT @llm_last_sql;
~~~

This is what the model wrote in an earlier test. Your output may differ. If `run_prompt()` already created the procedure, skip running this block.

~~~sql
DELIMITER //
CREATE PROCEDURE double_number(n INTEGER)
BEGIN
    SELECT 2 * n;
END; //
DELIMITER ;
~~~

### The model wrote it. Now MariaDB does the math.

`SHOW CREATE` displays the definition stored in the database. You can try these calls from a new connection, too.

~~~sql
SHOW CREATE PROCEDURE double_number;
CALL double_number(21);
CALL double_number(-3);
CALL double_number(0);
~~~

![MariaDB output](docs/images/terminal-double-number.svg)

<details>
<summary>Copyable text</summary>

~~~text
+-------+
| 2 * n |
+-------+
|    42 |
+-------+

+-------+
| 2 * n |
+-------+
|    -6 |
+-------+

+-------+
| 2 * n |
+-------+
|     0 |
+-------+
~~~

</details>

If you’d still like 1.5 billion parameters to weigh in on twice 21, ask the model to write the call as well.

~~~sql
CALL run_prompt('Call the stored procedure double_number with the integer 21. Return only the CALL statement.');
SELECT @llm_last_sql;
~~~

If the model writes `CALL double_number(21);`, the first result is `42` and the second is the SQL itself. The procedure stays in the database.

![MariaDB output](docs/images/terminal-prompt-call.svg)

<details>
<summary>Copyable text</summary>

~~~text
+-------+
| 2 * n |
+-------+
|    42 |
+-------+

+-------------------------+
| @llm_last_sql           |
+-------------------------+
| CALL double_number(21); |
+-------------------------+
~~~

</details>

### When you’re done with the procedure

Dropping the procedure takes a separate request. Check the MariaDB catalog afterwards. If `double_number` is gone, `remaining` will be `0`.

~~~sql
CALL run_prompt('Drop the stored procedure double_number. Return only the DROP PROCEDURE statement.');
SELECT @llm_last_sql;
SELECT COUNT(*) AS remaining
FROM information_schema.routines
WHERE routine_schema = 'gguf' AND routine_type = 'PROCEDURE'
  AND routine_name = 'double_number';
~~~

![MariaDB output](docs/images/terminal-remaining.svg)

<details>
<summary>Copyable text</summary>

~~~text
+-----------+
| remaining |
+-----------+
|         0 |
+-----------+
~~~

</details>

### If you’d rather read the SQL first

Save the answer in a variable so you can run exactly what you reviewed. Calling `run_prompt()` would ask the model for a fresh answer, even with the same prompt.

~~~sql
SET @sql = llm('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
SELECT @sql;
~~~

Continue in the same session only if the code looks right and `double_number` doesn’t already exist.

~~~sql
CALL run_generated(@sql);
CALL double_number(21);
~~~

![MariaDB output](docs/images/terminal-double-21.svg)

<details>
<summary>Copyable text</summary>

~~~text
+-------+
| 2 * n |
+-------+
|    42 |
+-------+
~~~

</details>

## ![](docs/images/stripe.svg) Try it locally

You’ll need Docker, Compose v2 and at least 25 GB of free disk space. On Windows, set Docker Desktop to use Linux containers. The InnoDB buffer pool defaults to 16 GiB. Leave some memory for the rest of the system, too. To try a smaller pool, run `export DECODER_POOL=3G` on Linux or `$env:DECODER_POOL='3G'` in PowerShell before starting the demo.

### Docker commands in your terminal

| Command | Purpose |
|---|---|
| `docker compose up -d --wait` | Start the demo and wait for the helpers. |
| `docker compose logs -f workers` | Follow download and import progress. |
| `docker compose ps` | Check container status. |
| `docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf` | Open the MariaDB client. |
| `docker compose down` | Stop the demo and keep both volumes. |

### 1. Start the demo

Run this from the repository root. You’ll need internet access the first time.

~~~sh
docker compose up -d --wait
~~~

![Both decoder and workers are healthy after startup](docs/images/step-1.svg)

On the first run, Docker builds the `workers` image and MariaDB sets up the SQL routines and fills the `shop` database with sample data from a fictional online store. You can try `ask_db()` on this data. Ask how many customers the store has, for example, and the model writes the query for MariaDB to run. The `workers` container downloads [SLMAgents Text2SQL R1 1.5B Q8_0](https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF) as a single 1.65 GB file and checks its SHA-256 hash. MariaDB imports the weights, builds the cache and compiles the graph.

By default, MariaDB uses **16 threads** for the parts of the model computation that can run in parallel. Your own connection does part of the work alongside 15 helper connections opened by the `workers` container. With `--wait`, Compose waits until all 15 helpers are ready. To follow the progress, open another terminal and run this command.

~~~sh
docker compose logs -f workers
~~~

If preparation stops halfway through, run `docker compose up -d --wait` again. Once the model is ready, subsequent starts skip the download and import.

### 2. Connect to MariaDB

Enter `local-neural` at the password prompt unless you set `DB_PASSWORD` before the first run. If you prefer your own database client, connect to `127.0.0.1:3311`.

~~~sh
docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf
~~~

![Connect and check that the model is ready](docs/images/step-2.svg)

The helpers stop after 40 minutes. Run `docker compose up -d --wait` again to bring them back.

### 3. Try the model

Check the model status. Once it says `ready`, try the `double_number` example. If the procedure already exists, start with `SHOW CREATE PROCEDURE double_number;`.

~~~sql
SELECT status FROM gg_model;
~~~

![MariaDB output](docs/images/terminal-ready.svg)

<details>
<summary>Copyable text</summary>

~~~text
+--------+
| status |
+--------+
| ready  |
+--------+
~~~

</details>

To test execution without the model, run the script below. It creates a uniquely named procedure, calls it twice and drops it. Expect `42`, `-6` and `remaining = 0`. It leaves `double_number` alone.

~~~sql
SOURCE /project/tests/run-prompt.sql
~~~

![MariaDB output](docs/images/terminal-execution-test.svg)

<details>
<summary>Copyable text</summary>

~~~text
+--------+
| result |
+--------+
|     42 |
+--------+

+--------+
| result |
+--------+
|     -6 |
+--------+

+-----------+
| remaining |
+-----------+
|         0 |
+-----------+
~~~

</details>

## ![](docs/images/stripe.svg) How many customers does the shop have?

The demo loads the [sample store data](sql/08-shop.sql) on first startup. The five tables hold customers (`customers`), product categories (`categories`), products (`products`), orders (`orders`) and line items (`order_items`). The customers are fictional. Sadly, so is the revenue.

Use `ask_db()` to ask how many customers are in the `customers` table. The model receives the table and column names and writes the SQL. `shop.run_select()` checks and runs the query. The result is **7 customers**.

~~~sql
CALL ask_db('How many customers are there?');
~~~

![MariaDB output](docs/images/terminal-ask-db.svg)

<details>
<summary>Copyable text</summary>

~~~text
+--------------------------------+
| generated_sql                  |
+--------------------------------+
| SELECT COUNT(*) FROM customers |
+--------------------------------+

+----------+
| COUNT(*) |
+----------+
|        7 |
+----------+
~~~

</details>

![How a question becomes a checked SELECT and a result](docs/images/flow-en.svg)

The next tests check the shop’s read restrictions and the model’s answer. Those restrictions do not apply to `run_prompt()`.

~~~sql
SELECT shop.db_schema();
SOURCE /project/tests/ask-db-guard.sql
SOURCE /project/tests/ask-db.sql
~~~

![ask_db prints the generated SQL followed by the result 7](docs/images/step-3.svg)

The first test checks permissions without calling the model. All eight disallowed inputs should be rejected. The second test asks the model for the customer count and runs a separate query to check it. Compare the numbers, then check the table name. The next example shows why.

## ![](docs/images/stripe.svg) How many orders has the shop received?

To read the SQL before running it, call `generate_sql()`. Keep the same connection open for the next few commands. That’s where `@query` lives.

~~~sql
CALL generate_sql('How many orders are there?', @query);
SELECT @query;
~~~

![MariaDB output](docs/images/terminal-orders-query.svg)

<details>
<summary>Copyable text</summary>

~~~text
+-----------------------------+
| @query                      |
+-----------------------------+
| SELECT COUNT(*) FROM orders |
+-----------------------------+
~~~

</details>

Review the generated SQL, then run it through the shop’s read-only procedure.

~~~sql
CALL shop.run_select(@query);
~~~

![MariaDB output](docs/images/terminal-orders-count.svg)

<details>
<summary>Copyable text</summary>

~~~text
+----------+
| COUNT(*) |
+----------+
|        7 |
+----------+
~~~

</details>

Seven again. Bela ordered twice and Gabi never ordered. If you only check the number, the model can count the wrong table and still get full marks.

### Shutting down

Type `quit` to leave MariaDB, then run `docker compose down` in your terminal. Docker keeps `Text2SQL-Q8_0.gguf` in the `model-cache` volume and the prepared database in `decoder-vector`. **Adding `--volumes` deletes both.**

## ![](docs/images/stripe.svg) Program architecture

The `workers` container downloads the model, splits it locally into temporary 16 MiB chunks for import and removes them after conversion. It also opens the helper connections. MariaDB in the `decoder` container does all the model computation.

![Compose services, persistent volumes and MariaDB schemas](docs/images/architecture-en.svg)

The [importer](sql/07-import.sql) verifies the file chunks and the [GGUF parser](sql/01-gguf.sql) reads the metadata. The `gg_op` table stores [graph](sql/02-graph.sql) operations and `gg_link` records their dependencies. The [prepared weights](sql/03-cache.sql) live in InnoDB tables.

The [tokenizer](sql/04-tokenizer.sql) splits the question into tokens. The [graph executor](sql/06-executor.sql) schedules [transformer](sql/05-transformer.sql) operations according to their dependencies. Independent operations can run in parallel as soon as all their inputs are ready. The model generates the answer one token at a time.

[run_prompt()](sql/run-prompt.sql) stores the response from `llm()` in `@llm_last_sql` and passes it to `run_generated()`. The latter strips optional Markdown fences and client-side `DELIMITER` lines. `EXECUTE IMMEDIATE` accepts a single SQL statement. A `CREATE PROCEDURE` with a `BEGIN … END` body counts as one statement.

### Keep the shop fictional

The `neural` developer account manages the model database. [ask_db()](sql/ask.sql) passes your question and the shop’s table and column names to the model. It leaves out the rows. Shop questions can be up to 500 characters long, with up to 128 tokens of generated SQL.

The model was trained on SQLite. Sometimes MariaDB will reject the SQL. Sometimes it’ll happily run a query that answers a different question.

[shop.run_select()](sql/08-shop.sql) runs a single `SELECT` with the privileges of a locked reader account. Its filter rejects comments, string literals, subqueries and functions outside a short allowlist. These checks are specific to the demo. Use a separate local instance with synthetic data.
