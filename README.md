# ![SQL-LLM](docs/images/sql-llm.png)

[Magyarul 🇭🇺](README.hu.md)

**A language model with 1.5 billion parameters runs natively in SQL, right inside MariaDB.**

When you type `SELECT llm('…');`, MariaDB tokenizes your prompt, multiplies the matrices, computes attention and picks the next token. Your question stays in the database. The whole thing runs on a CPU without Python, a GPU or a separate inference server.

It started with three questions.

What if a database could run a language model?

What if we asked that model to write SQL?

**And what if the database could use that SQL to rewrite itself?**

The first two work. At the third question, the engineer on the poster took both hands off the keyboard. The typing continued.

## ![](docs/images/stripe.svg) A stored procedure from a single SELECT

We could have typed `SELECT 21 * 2;`. Instead, we asked a language model to write a stored procedure that doubles an integer.

~~~sql
SELECT llm('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
~~~

Here’s its first attempt.

~~~sql
DELIMITER //
CREATE PROCEDURE double_number(n INTEGER)
BEGIN
    SELECT 2 * n;
END; //
DELIMITER ;
~~~

`llm()` returns text. We read the code, then ran it **without changing a line** in a separate MariaDB 11.8 instance with networking disabled. We tried three inputs.

| Call | Result |
|---|---:|
| `CALL double_number(21);` | 42 |
| `CALL double_number(-3);` | -6 |
| `CALL double_number(0);` | 0 |

For now, the database only rewrites itself on the poster. You decide what to do with the code it writes.

## ![](docs/images/stripe.svg) How many customers do we have?

We opened a shop for the demo. It has five tables, fictional customers and, sadly, fictional revenue.

`ask_db()` shows you the SQL the model wrote. If the query passes the checks, `shop.run_select()` runs it with read-only access to the shop. Our `SELECT` counted **7 customers**.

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

You’ll need Docker, Compose v2 and at least 25 GB of free disk space. On Windows, set Docker Desktop to use Linux containers.

The InnoDB buffer pool defaults to 16 GiB. Leave some memory for the rest of the system, too. To try a smaller pool, run `export DECODER_POOL=3G` on Linux or `$env:DECODER_POOL='3G'` in PowerShell before starting the demo.

### 1. Start the demo

Run this from the repository root. You’ll need internet access the first time.

~~~sh
docker compose up -d --wait
~~~

![Both decoder and workers are healthy after startup](docs/images/step-1.svg)

On the first run, Docker builds the `workers` image and MariaDB sets up the SQL routines and the five shop tables. The `workers` container downloads [SLMAgents Text2SQL R1 1.5B Q8_0](https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF) as a single 1.65 GB file and checks its SHA-256 hash.

MariaDB imports the weights, builds the cache and compiles the graph. The `--wait` flag waits for all 15 helper connections. To see what’s happening, open another terminal and follow the log.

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

### 3. Give the model something to do

At the MariaDB prompt, run `SELECT status FROM gg_model;`. Once it says `ready`, try the `SELECT llm(...)` query at the top of this page. You’ll get the source code back as text. The `double_number` procedure won’t appear in your database unless you create it yourself.

To try the shop demo, inspect the schema the model sees, then run the two tests.

~~~sql
SELECT shop.db_schema();
SOURCE /project/tests/ask-db-guard.sql
SOURCE /project/tests/ask-db.sql
~~~

![ask_db prints the generated SQL followed by the result 7](docs/images/step-3.svg)

The first test checks permissions without calling the model. All eight disallowed inputs should be rejected. The second test asks the model for the customer count and runs a separate query to check it. Compare the numbers, then check the table name. The next example shows why.

## ![](docs/images/stripe.svg) More queries and results

### How many orders are there?

To read the SQL before running it, call `generate_sql()`. Keep the same connection open for the next few commands. That’s where `@query` lives.

~~~sql
CALL generate_sql('How many orders are there?', @query);
SELECT @query;
~~~

~~~text
@query
SELECT COUNT(*) FROM orders
~~~

That’s the query we got. Review yours before passing it to the shop’s read-only procedure.

~~~sql
CALL shop.run_select(@query);
~~~

~~~text
COUNT(*)
7
~~~

Seven again. Bela ordered twice and Gabi never ordered. A model that counts customers instead of orders can get full marks for the wrong answer.

### How many customers live in each city?

We wrote the next two queries by hand. You can use them to check the shop data without waiting for the model.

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

Anna placed the biggest single order. Bela wins on aggregate, which is convenient because we have a function for that.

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

Type `quit` to leave MariaDB, then run `docker compose down` in your terminal. Docker keeps `Text2SQL-Q8_0.gguf` in the `model-cache` volume and the prepared database in `decoder-vector`. **Adding `--volumes` deletes both.**

## ![](docs/images/stripe.svg) Program architecture

The `workers` container downloads the model, splits it locally into temporary 16 MiB chunks for import and removes them after conversion. It also opens the helper connections. MariaDB in the `decoder` container does all the model computation.

![Compose services, persistent volumes and MariaDB schemas](docs/images/architecture-en.svg)

| SQL files | What happens |
|---|---|
| [01](sql/01-gguf.sql), [07](sql/07-import.sql) | Verify parts and index GGUF metadata and tensor offsets. |
| [02](sql/02-graph.sql), [03](sql/03-cache.sql) | Store operations in `gg_op`, dependencies in `gg_link` and prepared weights in InnoDB. |
| [04](sql/04-tokenizer.sql), [05](sql/05-transformer.sql), [06](sql/06-executor.sql) | Tokenize the prompt, execute the compiled graph and generate one token at a time. Independent operations can run together once their inputs are ready. |
| [ask](sql/ask.sql), [08](sql/08-shop.sql) | Add table and column names to the question, call `llm()`, show the SQL and pass it to `shop.run_select`. |

### Keep the shop fictional

Use a separate local instance with synthetic data. The `neural` developer account manages the model database. `ask_db()` sends the model your question and the shop’s table and column names. It leaves out the rows. Shop questions can be up to 500 characters long, with up to 128 tokens of generated SQL.

The model was trained on SQLite. Sometimes MariaDB will reject the SQL. Sometimes it’ll happily run a query that answers a different question.

`shop.run_select()` runs a single `SELECT` with the privileges of a locked reader account. Its filter rejects comments, string literals, subqueries and functions outside a short allowlist. These checks are specific to the demo. Keep it away from production data.
