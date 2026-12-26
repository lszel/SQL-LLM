# ![SQL-LLM](docs/images/sql-llm.png)

[Magyarul 🇭🇺](README.hu.md)

**I run a language model with 1.5 billion parameters natively in SQL, right inside MariaDB.** When I type `SELECT llm('…');`, I use SQL routines for everything from tokenization and matrix multiplication to attention and next-token selection. My question stays in the database. I run the whole thing on a CPU without Python, a GPU or a separate inference server.

What if I could run a language model inside a database? What if I asked it to write SQL? **And what if the database could use that SQL to rewrite itself?**

I got the first two working. For the third, all I have so far is a movie poster. The engineer has both hands in the air. The typing continues.

## ![](docs/images/stripe.svg) A stored procedure from a single SELECT

I could have typed `SELECT 21 * 2;`. Instead, I asked the model to write a stored procedure that doubles an integer.

~~~sql
SELECT llm('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
~~~

Here’s what I got on the first try.

~~~sql
DELIMITER //
CREATE PROCEDURE double_number(n INTEGER)
BEGIN
    SELECT 2 * n;
END; //
DELIMITER ;
~~~

`llm()` returns text, so I get to decide what to run. I reviewed the code and created the procedure **without changing a line** in a separate MariaDB 11.8 instance with networking disabled. I tried three inputs.

| Call | Result |
|---|---:|

| `CALL double_number(-3);` | -6 |
| `CALL double_number(0);` | 0 |

## ![](docs/images/stripe.svg) How many customers do I have?

I opened a shop for the demo. I have five tables, seven customers and, unfortunately, fictional revenue. When I call `ask_db()`, I get to see the SQL the model wrote. If it passes the checks, `shop.run_select()` runs it with read-only access to the shop. The `SELECT` did indeed count **7 customers**.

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

## ![](docs/images/stripe.svg) How I run the demo

I use Docker with Compose v2 and allow at least 25 GB of free disk space. On Windows, I run Docker Desktop with Linux containers. I set the default InnoDB buffer pool to 16 GiB. If that leaves too little memory for the rest of the system, I lower it to 3 GiB before startup with `export DECODER_POOL=3G` on Linux or `$env:DECODER_POOL='3G'` in PowerShell.

I start everything from the repository root. I need internet access the first time.

~~~sh
docker compose up -d --wait
~~~

![Both decoder and workers are healthy after startup](docs/images/step-1.svg)

On the first run, Docker builds the `workers` image and MariaDB sets up the SQL routines and the five shop tables. The `workers` container downloads [SLMAgents Text2SQL R1 1.5B Q8_0](https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF) as a single 1.65 GB file and checks its SHA-256 hash. MariaDB imports the weights, builds the cache and compiles the graph. While Compose waits for all 15 helper connections, I can follow the progress in another terminal.

~~~sh
docker compose logs -f workers
~~~

If setup stops halfway through, I run `docker compose up -d --wait` again. Once the model is ready, I can skip the download and import on subsequent starts.

Connection number 16 is mine. The default password is `local-neural`. To change it, I set `DB_PASSWORD` before the first run. If I’m using my own database client, I connect to `127.0.0.1:3311`.

~~~sh
docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf
~~~

![Connect and check that the model is ready](docs/images/step-2.svg)

The helpers stop after 40 minutes. I run `docker compose up -d --wait` to bring them back.

At the MariaDB prompt, I run `SELECT status FROM gg_model;`. Once I see `ready`, I can try the `SELECT llm(...)` example above. For the shop demo, I check the schema and run both tests.

~~~sql
SELECT shop.db_schema();
SOURCE /project/tests/ask-db-guard.sql
SOURCE /project/tests/ask-db.sql
~~~

![ask_db prints the generated SQL followed by the result 7](docs/images/step-3.svg)

I use the first test to check permissions without calling the model. I expect all eight disallowed inputs to be rejected. In the second test, I ask the model for the customer count and run a separate query to check it. I also check which table the model picked. Here’s why.

## ![](docs/images/stripe.svg) How many orders do I have?

When I want to read the SQL before running it, I call `generate_sql()`. I keep the same connection open for the next few commands because that’s where `@query` lives.

~~~sql
CALL generate_sql('How many orders are there?', @query);
SELECT @query;
~~~

~~~text
@query
SELECT COUNT(*) FROM orders
~~~

Once I’ve reviewed the SQL, I run it through the shop’s read-only procedure.

~~~sql
CALL shop.run_select(@query);
~~~

~~~text
COUNT(*)
7
~~~

Seven again. Bela ordered twice and Gabi never ordered. If I count customers instead of orders, I can get full marks for the wrong answer.

### How many customers live in each city?

I wrote the next two queries by hand so I can check the shop data without waiting for the model.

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

If I went by the largest single order, I’d give the prize to Anna. Once I add up the orders, Bela wins.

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

I type `quit` to leave MariaDB, then run `docker compose down` in the terminal. Docker keeps `Text2SQL-Q8_0.gguf` in the `model-cache` volume and the prepared database in `decoder-vector`. Adding `--volumes` would delete both.

## ![](docs/images/stripe.svg) Program architecture

I use the `workers` container to download the model and open the helper connections. For import, I split the file into temporary 16 MiB chunks and remove them after conversion. I leave all the model computation to MariaDB in the `decoder` container.

![Compose services, persistent volumes and MariaDB schemas](docs/images/architecture-en.svg)

I verify the file chunks during [import](sql/07-import.sql) and read the metadata with the [GGUF parser](sql/01-gguf.sql). I store the [graph](sql/02-graph.sql) operations in `gg_op`, their dependencies in `gg_link` and the [prepared weights](sql/03-cache.sql) in InnoDB tables.

I split the question into tokens with the [tokenizer](sql/04-tokenizer.sql), then generate the answer one token at a time with the [transformer](sql/05-transformer.sql) and [graph executor](sql/06-executor.sql). I run independent operations in parallel as soon as all their inputs are ready.

### Why I keep the shop fictional

I manage the model database with the `neural` account. When I call [ask_db()](sql/ask.sql), I give the model my question and the shop’s table and column names. I leave out the rows. I limit shop questions to 500 characters and generated SQL to 128 tokens.

The model was trained on SQLite. Sometimes MariaDB rejects the SQL. I worry more when it runs perfectly and gives me the answer to an entirely different question.

I use [shop.run_select()](sql/08-shop.sql) to run a single `SELECT` with the privileges of a locked reader account. I filter out comments, string literals, subqueries and functions outside a short allowlist. I built those checks for this demo. I wouldn’t point it at a production database.
