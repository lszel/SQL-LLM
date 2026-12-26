# ![SQL-LLM](docs/images/sql-llm.png)

[Magyarul 🇭🇺](README.hu.md)

**A language model with 1.5 billion parameters running natively in SQL, right inside MariaDB.**

When I run `SELECT llm('…');`, SQL routines handle everything from tokenizing the text and multiplying matrices to computing attention weights and picking the next token. No GPU, no Python, no model server. Just plain SQL.

I asked myself three questions.<br>
What if I ran a language model inside a database?<br>
What if I asked that model to write SQL?<br>
**And what if the database could use that SQL to rewrite itself?**

Hold my beer.

With `SELECT llm(...)`, I get the code back. With `CALL run_prompt(...)`, I let MariaDB run whatever SQL the model writes, right away. One prompt can leave me with a real stored procedure I can call again tomorrow. I think this is where the engineer on the poster started to worry.

## ![](docs/images/stripe.svg) Three prompts, one stored procedure

**Use an isolated, disposable database.** `run_prompt()` runs the model’s SQL with your privileges, without approval or an operation filter. A misunderstood request can delete data. To review the code first, use `SELECT llm(...)` and run the reviewed SQL yourself. Calling `run_prompt()` would generate a fresh answer.

First, ask the model to write a procedure that adds 17 and 25. Once created, the procedure stays in the database. You’ll have to wait a little longer for 42.

~~~sql
CALL run_prompt('Write a MariaDB stored procedure named add_numbers with no parameters that returns the sum of 17 and 25 using SELECT.');
~~~

Now ask the model to call the procedure. You can even do this in a new session.

~~~sql
CALL run_prompt('Call the stored procedure add_numbers with no arguments. Return only the CALL statement.');
~~~

~~~text
result
42
~~~

In the test, the model wrote `CALL add_numbers();`. The stored procedure returned **42**. Next time you want the sum, you can call the procedure directly. All 1.5 billion parameters can take a coffee break.

To inspect the last model response, run this in the same session.

~~~sql
SELECT @llm_last_sql;
~~~

**Run the next example only when you’re done with the procedure.** The demo never drops it automatically.

~~~sql
CALL run_prompt('Drop the stored procedure add_numbers. Return only the DROP PROCEDURE statement.');
~~~

The model writes the SQL on each call, so it can get the name or even the operation wrong. [run_generated()](sql/run-prompt.sql) strips optional Markdown fences and client-side `DELIMITER` lines. MariaDB then runs one complete statement with `EXECUTE IMMEDIATE`. A `CREATE PROCEDURE` with a `BEGIN … END` body counts as one statement.

## ![](docs/images/stripe.svg) If you want to see the code first

If all you need is twice 21, `SELECT 21 * 2;` will do. But if you happen to have 1.5 billion parameters lying around, ask the model to write a stored procedure.

~~~sql
SELECT llm('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
~~~

Here’s what the model wrote on its first try.

~~~sql
DELIMITER //
CREATE PROCEDURE double_number(n INTEGER)
BEGIN
    SELECT 2 * n;
END; //
DELIMITER ;
~~~

`llm()` returns the code as text. If you want to try the procedure, review the SQL first and run it in a separate test database. The code above **worked without edits** in a MariaDB 11.8 instance with networking disabled.

~~~sql
CALL double_number(21);  --  42
CALL double_number(-3);  --  -6
CALL double_number(0);   --   0
~~~

## ![](docs/images/stripe.svg) How many customers does the shop have?

The demo shop has five tables and, sadly, its revenue is just as fictional as its customers. `ask_db()` shows you the SQL the model wrote. If the query passes the checks, `shop.run_select()` runs it with read-only access to the shop. The `SELECT` counted **7 customers**.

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

You’ll need Docker, Compose v2 and at least 25 GB of free disk space. On Windows, set Docker Desktop to use Linux containers. The InnoDB buffer pool defaults to 16 GiB. Leave some memory for the rest of the system, too. To try a smaller pool, run `export DECODER_POOL=3G` on Linux or `$env:DECODER_POOL='3G'` in PowerShell before starting the demo.

### 1. Start the demo

Run this from the repository root. You’ll need internet access the first time.

~~~sh
docker compose up -d --wait
~~~

![Both decoder and workers are healthy after startup](docs/images/step-1.svg)

On the first run, Docker builds the `workers` image and MariaDB sets up the SQL routines and the five shop tables. The `workers` container downloads [SLMAgents Text2SQL R1 1.5B Q8_0](https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF) as a single 1.65 GB file and checks its SHA-256 hash. MariaDB imports the weights, builds the cache and compiles the graph.

With `--wait`, Compose waits for all 15 helper connections. To follow the progress, open another terminal and run this command.

~~~sh
docker compose logs -f workers
~~~

If preparation stops halfway through, run `docker compose up -d --wait` again. Once the model is ready, subsequent starts skip the download and import.

### 2. Connect to MariaDB

Connection number 16 is yours. Enter `local-neural` at the password prompt unless you set `DB_PASSWORD` before the first run. If you prefer your own database client, connect to `127.0.0.1:3311`.

~~~sh
docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf
~~~

![Connect and check that the model is ready](docs/images/step-2.svg)

The helpers stop after 40 minutes. Run `docker compose up -d --wait` again to bring them back.

### 3. Try the model

At the MariaDB prompt, run `SELECT status FROM gg_model;`. Once it says `ready`, you can try the examples above. To check the executor without calling the model, run the test below. It creates a procedure of its own, calls it twice and drops it. Expect `42`, `-6` and `remaining = 0`.

~~~sql
SOURCE /project/tests/run-prompt.sql
~~~

The shop demo uses a separate path. Its `ask_db()` procedure accepts only a checked `SELECT`. That restriction does not apply to `run_prompt()`.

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

~~~text
@query
SELECT COUNT(*) FROM orders
~~~

Review the generated SQL, then run it through the shop’s read-only procedure.

~~~sql
CALL shop.run_select(@query);
~~~

~~~text
COUNT(*)
7
~~~

Seven again. Bela ordered twice and Gabi never ordered. If you only check the number, the model can count the wrong table and still get full marks.

### How many customers live in each city?

Use these two hand-written queries to check the shop data without waiting for the model.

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

Anna placed the largest single order. Add up each customer’s orders, though, and Bela takes the lead.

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

### Shutting down

Type `quit` to leave MariaDB, then run `docker compose down` in your terminal. Docker keeps `Text2SQL-Q8_0.gguf` in the `model-cache` volume and the prepared database in `decoder-vector`. **Adding `--volumes` deletes both.**

## ![](docs/images/stripe.svg) Program architecture

The `workers` container downloads the model, splits it locally into temporary 16 MiB chunks for import and removes them after conversion. It also opens the helper connections. MariaDB in the `decoder` container does all the model computation.

![Compose services, persistent volumes and MariaDB schemas](docs/images/architecture-en.svg)

The [importer](sql/07-import.sql) verifies the file chunks and the [GGUF parser](sql/01-gguf.sql) reads the metadata. The `gg_op` table stores [graph](sql/02-graph.sql) operations and `gg_link` records their dependencies. The [prepared weights](sql/03-cache.sql) live in InnoDB tables.

The [tokenizer](sql/04-tokenizer.sql) splits the question into tokens. The [graph executor](sql/06-executor.sql) schedules [transformer](sql/05-transformer.sql) operations according to their dependencies. Independent operations can run in parallel as soon as all their inputs are ready. The model generates the answer one token at a time.

### Keep the shop fictional

The `neural` developer account manages the model database. [ask_db()](sql/ask.sql) passes your question and the shop’s table and column names to the model. It leaves out the rows. Shop questions can be up to 500 characters long, with up to 128 tokens of generated SQL.

The model was trained on SQLite. Sometimes MariaDB will reject the SQL. Sometimes it’ll happily run a query that answers a different question.

[shop.run_select()](sql/08-shop.sql) runs a single `SELECT` with the privileges of a locked reader account. Its filter rejects comments, string literals, subqueries and functions outside a short allowlist. These checks are specific to the demo. Use a separate local instance with synthetic data.
