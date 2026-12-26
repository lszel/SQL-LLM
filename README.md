# ![SQL-LLM](docs/images/sql-llm.png)

[Magyarul 🇭🇺](README.hu.md)

What if a database could run a language model?

What if we could ask that model to write SQL?

**And what if the database could use that SQL to rewrite itself?**

We tried the first two. At the third question, the engineer on the poster took his hands off the keyboard. The typing continued.

## ![](docs/images/stripe.svg) A stored procedure from a single SELECT

We asked a language model running inside MariaDB to write a stored procedure that doubles an integer. The model has 1.5 billion parameters. **Its first answer worked without edits.**

~~~sql
SELECT llm('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
~~~

**Here’s what the model wrote.**

~~~sql
DELIMITER //
CREATE PROCEDURE double_number(n INTEGER)
BEGIN
    SELECT 2 * n;
END; //
DELIMITER ;
~~~

`llm()` returns the code as text. We reviewed it, created the procedure in a separate MariaDB 11.8 instance with networking disabled and tried three inputs.

| Call | Result |
|---|---:|
| `CALL double_number(21);` | 42 |
| `CALL double_number(-3);` | -6 |
| `CALL double_number(0);` | 0 |

For now, the database only rewrites itself on the poster. In the demo, we decide whether to install the procedure the model wrote.

The fun part is where the model runs. MariaDB imports the GGUF, builds a graph, computes attention and generates tokens using SQL routines. Docker handles the download and starts the database connections. No Python, GPU or inference service is required.

## ![](docs/images/stripe.svg) How many customers do we have?

In the second example, `ask_db()` shows the SQL the model wrote and runs it through the demo shop’s restricted reader. The `SELECT` returned a count of **7 customers**.

~~~sql
CALL ask_db('How many customers are there?');
~~~

~~~text
generated_sql
SELECT COUNT(*) FROM customers

COUNT(*)
7
~~~

![How a question becomes a checked SELECT and a result](docs/images/flow-en.svg)

## ![](docs/images/stripe.svg) Try it locally

Use Docker with Compose v2. On Windows use Docker Desktop with Linux containers. Allow at least 25 GB of free disk space. The default InnoDB pool is 16 GiB. Leave extra memory for MariaDB and Docker. On smaller machines run `export DECODER_POOL=3G` (Linux) or `$env:DECODER_POOL='3G'` (Windows) before startup.

### 1. Start the demo

Run this command from the repository root on Linux or Windows. The first run needs internet access to build the worker image and download the model from Hugging Face.

~~~sh
docker compose up -d --wait
~~~

![Both decoder and workers are healthy after startup](docs/images/step-1.svg)

The downloader checks the SHA-256 of the pinned [SLMAgents Text2SQL R1 1.5B Q8_0](https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF) file (1.65 GB). The first startup installs SQL and five fictional shop tables on an empty volume. The `workers` container connects to MariaDB, imports the weights, builds the cache, compiles the graph and starts 15 helper connections. All model computations run in the `decoder` database. The command waits for the helpers. Follow progress from another terminal with `docker compose logs -f workers`. If model preparation stops, rerun `docker compose up -d --wait`. When the database is ready, startup skips the model download and import.

Docker downloads one file, `Text2SQL-Q8_0.gguf`, to the `model-cache` volume. The importer splits it locally into temporary 16 MiB parts for MariaDB and removes them after conversion. MariaDB stores its data in `decoder-vector`. Both survive `docker compose down`. Adding `--volumes` deletes both, including the prepared model.

### 2. Open the 16th connection.

The helpers stop after 40 minutes. Run `docker compose up -d --wait` again to start them after they exit. Enter `local-neural` unless you set `DB_PASSWORD` before first startup. The host port is `127.0.0.1:3311`.

~~~sh
docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf
~~~

![Connect and check that the model is ready](docs/images/step-2.svg)

### 3. Try procedure generation and the shop query

Run `SELECT status FROM gg_model;` at the MariaDB prompt. When it returns `ready`, paste the opening `SELECT llm(...)` query. The output may vary. Starting the demo does not install the generated procedure.

The commands below show the shop schema, test the reader’s permissions and ask for the customer count.

~~~sql
SELECT shop.db_schema();
SOURCE /project/tests/ask-db-guard.sql
SOURCE /project/tests/ask-db.sql
~~~

![ask_db prints the generated SQL followed by the result 7](docs/images/step-3.svg)

Expect eight rejected inputs, seven customers and Bela leading the sales ranking with 275. The final script prints the model query, result, timing and a reference count. Compare the rows. A convincing column name is no guarantee of arithmetic talent.

## ![](docs/images/stripe.svg) More queries and results

### How many orders are there?

`ask_db()` generates and runs the query in one call. Use `generate_sql()` to inspect the SQL first. Stay in the same session so you can reuse `@query`.

~~~sql
CALL generate_sql('How many orders are there?', @query);
SELECT @query;
~~~

~~~text
@query
SELECT COUNT(*) FROM orders
~~~

This is what the model returned in our demo. After reviewing it, run it through the restricted reader.

~~~sql
CALL shop.run_select(@query);
~~~

~~~text
COUNT(*)
7
~~~

Seven again. One customer ordered twice and another never ordered. Check the table name as well as the number.

### How many customers live in each city?

These two hand-written queries use the demo reader. Run them to check the data without calling the model.

~~~sql
CALL shop.run_select('SELECT city, COUNT(*) AS total FROM customers GROUP BY city ORDER BY total DESC, city');
~~~

| city | total |
|---|---:|
| Budapest | 2 |
| Szeged | 2 |
| Eger | 1 |
| Gyor | 1 |
| Pecs | 1 |

### Who spent the most?

The query adds up orders by customer. Bela’s two orders put him ahead of Anna’s one big purchase.

~~~sql
CALL shop.run_select('SELECT c.name, SUM(o.amount) AS revenue FROM customers c JOIN orders o ON o.customer_id=c.id GROUP BY c.id,c.name ORDER BY revenue DESC LIMIT 5');
~~~

| name | revenue |
|---|---:|
| Bela | 275.00 |
| Anna | 250.00 |
| Csilla | 200.00 |
| Eszter | 100.00 |
| David | 50.00 |

### Stopping the demo

Exit with `quit`. Run `docker compose down` in your terminal to stop. The named volume persists. For the next session run `docker compose up -d --wait` and resume at step 2.

## ![](docs/images/stripe.svg) Program architecture

![Compose services, persistent volumes and MariaDB schemas](docs/images/architecture-en.svg)

| SQL files | What happens |
|---|---|
| [01](sql/01-gguf.sql), [07](sql/07-import.sql) | Verify parts and index GGUF metadata and tensor offsets. |
| [02](sql/02-graph.sql), [03](sql/03-cache.sql) | Store operations in `gg_op`, dependencies in `gg_link` and prepared weights in InnoDB. |
| [04](sql/04-tokenizer.sql), [05](sql/05-transformer.sql), [06](sql/06-executor.sql) | Tokenize the prompt, execute the compiled graph and generate one token at a time. Independent operations can run together once their inputs are ready. |
| [ask](sql/ask.sql), [08](sql/08-shop.sql) | Add table and column names to the question, call `llm()`, show the SQL and pass it to `shop.run_select`. |

### Keep the shop fictional

Use a dedicated local instance with synthetic data. The developer account controls the model schema. The prompt includes schema names and the question, omitting table rows. Questions are limited to 500 characters and generation to 128 tokens. The model was trained for SQLite and can produce incorrect or unsupported SQL. A locked reader runs a restricted single SELECT. Comments, string literals, subqueries and arbitrary functions are rejected. This is a demo with limited checks. Keep it away from production databases.
