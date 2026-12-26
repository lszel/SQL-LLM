# ![SQL-LLM](docs/images/sql-llm.png)

[English](README.md)

Mi lenne, ha egy adatbázis maga is tudna nyelvi modellt futtatni?

Mi lenne, ha ezzel a modellel SQL-parancsokat írathatnánk?

**És mi lenne, ha az adatbázis így saját magát is átírhatná?**

Az első kettőt kipróbáltuk. A harmadiknál a plakáton látható mérnök levette a kezét a billentyűzetről. A gépelés folytatódott.

## ![](docs/images/stripe.svg) Tárolt eljárás egyetlen SELECT-ből

A MariaDB-ben futó másfél milliárd paraméteres modellt megkértük, hogy írjon egy egész számot megduplázó tárolt eljárást. **Az első válasza módosítás nélkül működött.**

~~~sql
SELECT llm('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
~~~

**Ezt írta a modell.**

~~~sql
DELIMITER //
CREATE PROCEDURE double_number(n INTEGER)
BEGIN
    SELECT 2 * n;
END; //
DELIMITER ;
~~~

Az `llm()` szövegként adja vissza a kódot. Átnéztük, majd egy külön, hálózatról leválasztott MariaDB 11.8-as tesztpéldányban létrehoztuk az eljárást, és három bemenettel kipróbáltuk.

| Meghívás | Eredmény |
|---|---:|
| `CALL double_number(21);` | 42 |
| `CALL double_number(-3);` | -6 |
| `CALL double_number(0);` | 0 |

Az önátírás egyelőre a plakát története. A demóban mi döntjük el, hogy a modell által írt eljárást telepítjük-e.

A kísérlet érdekessége, hogy a MariaDB maga futtatja a modellt. A GGUF beolvasását, a gráf felépítését, a figyelmi mechanizmus számításait és a tokenek előállítását SQL-rutinok végzik. A Docker gondoskodik a letöltésről és az adatbázis-kapcsolatok indításáról. Python, GPU és külön modellszerver nélkül is működik.

## ![](docs/images/stripe.svg) Hány ügyfelünk van?

A második példában az `ask_db()` megmutatja a modell által írt SQL-t, majd a demóbolt korlátozott olvasójával futtatja a lekérdezést. A `SELECT` eredménye szerint **7 ügyfelünk van**.

~~~sql
CALL ask_db('How many customers are there?');
~~~

~~~text
generated_sql
SELECT COUNT(*) FROM customers

COUNT(*)
7
~~~

![A kérdéstől a séma és a modell segítségével a jóváhagyott SELECT eredményéig](docs/images/flow-hu.svg)

## ![](docs/images/stripe.svg) Próbáld ki helyben

A futtatáshoz Docker, Compose v2 és legalább 25 GB szabad tárhely kell. Windowson Linux-konténereket futtató Docker Desktopot használj. Az InnoDB gyorsítótára alapból 16 GiB. Ezen felül a MariaDB és a Docker többi részének is hagyj memóriát. Kisebb gépen indítás előtt add ki Linuxon az `export DECODER_POOL=3G`, Windowson a `$env:DECODER_POOL='3G'` parancsot.

### 1. A demó indítása

Linuxon és Windowson is a projekt gyökeréből futtasd az alábbi parancsot. Az első indításkor internetkapcsolat kell a segédkonténer összeállításához és a modell letöltéséhez a Hugging Face-ről.

~~~sh
docker compose up -d --wait
~~~

![Indítás után a decoder és a workers is üzemkész](docs/images/step-1.svg)

A letöltő SHA-256 ellenőrzőösszeggel azonosítja az [SLMAgents Text2SQL R1 1.5B Q8_0](https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF) modell rögzített, 1,65 GB-os változatát. Az első indítás üres köteten telepíti az SQL-rutinokat és a képzeletbeli bolt öt tábláját. A `workers` konténer csatlakozik a MariaDB-hez, elindítja a súlyok importját, a gyorsítótár felépítését és a gráf előfordítását, majd megnyit 15 segédkapcsolatot. A modell minden számítása a `decoder` adatbázisában fut. A parancs megvárja a segédkapcsolatokat. A folyamatot másik terminálban a `docker compose logs -f workers` paranccsal követheted. Ha a modell előkészítése félbeszakad, futtasd újra a `docker compose up -d --wait` parancsot. Ha az adatbázis már kész, az indítás kihagyja a modell letöltését és importját.

A Docker egyetlen fájlt tölt le a `model-cache` kötetre (`Text2SQL-Q8_0.gguf`). Az importáló helyben 16 MiB-os darabokat készít a MariaDB számára, majd az átalakítás után törli őket. A MariaDB adatai a `decoder-vector` kötetre kerülnek. A `docker compose down` mindkettőt megőrzi. A `--volumes` kapcsoló mindkettőt törli az előkészített modellel együtt.

### 2. Lépj be a tizenhatodik kapcsolaton.

A segédkapcsolatok 40 perc után leállnak. Utána a `docker compose up -d --wait` paranccsal indíthatod újra őket. A jelszó `local-neural`, ha az első indítás előtt nem állítottad át a `DB_PASSWORD` változót. A gépeden a szervert a `127.0.0.1:3311` címen éred el.

~~~sh
docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf
~~~

![Belépés és a ready állapot ellenőrzése](docs/images/step-2.svg)

### 3. Próbáld ki az eljárásírást és a lekérdezést

A MariaDB parancssorában futtasd a `SELECT status FROM gg_model;` parancsot. Ha az eredmény `ready`, másold be a nyitó példa `SELECT llm(...)` lekérdezését. A válasz eltérhet a fenti mintától. A generált eljárás létrehozása nem része a demó indításának.

Az alábbi parancsok megmutatják a bolt sémáját, tesztelik a jogosultságokat, majd felteszik az ügyfélszámra vonatkozó kérdést.

~~~sql
SELECT shop.db_schema();
SOURCE /project/tests/ask-db-guard.sql
SOURCE /project/tests/ask-db.sql
~~~

![Az ask_db kiírja a generált SQL-t, majd a 7-es eredményt](docs/images/step-3.svg)

A gyors teszt nyolc tiltott bemenetet utasít el, hét ügyfelet talál, és a vásárlók rangsorában Bela vezet 275-tel. Az utolsó szkript kiírja a modell lekérdezését, az eredményt, a futásidőt és egy ellenőrző számlálás eredményét. Vesd össze a két számot. A magabiztos oszlopnév még nem garancia a helyes válaszra.

## ![](docs/images/stripe.svg) További lekérdezések és eredmények

### Hány rendelés van?

Az `ask_db()` egyszerre generálja és futtatja a lekérdezést. Ha előbb elolvasnád az SQL-t, használd a `generate_sql()` eljárást. Ugyanabban a kapcsolatban maradj, mert az `@query` változó csak ott érhető el.

~~~sql
CALL generate_sql('How many orders are there?', @query);
SELECT @query;
~~~

~~~text
@query
SELECT COUNT(*) FROM orders
~~~

A demóban ezt az SQL-t kaptuk. Ellenőrzés után futtasd a korlátozott olvasóval.

~~~sql
CALL shop.run_select(@query);
~~~

~~~text
COUNT(*)
7
~~~

Megint hét. Az egyik ügyfél kétszer rendelt, egy másik még egyszer sem. A táblanévre is érdemes ránézni.

### Melyik városban hány ügyfél van?

A következő két SQL-t kézzel írtuk. A demó olvasási jogosultságaival azonnal ellenőrizheted az adatokat, modellhívás nélkül.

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

### Kik költöttek a legtöbbet?

A lekérdezés ügyfelenként összeadja a rendelések értékét. Bela két rendelése együtt megelőzi Anna egyetlen nagy vásárlását.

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

### Leállítás

A `quit` paranccsal lépj ki, majd a terminálban a `docker compose down` paranccsal állítsd le a szervert. Az adatbázis a köteten megmarad. Legközelebb a `docker compose up -d --wait` után a 2. lépéstől folytathatod.

## ![](docs/images/stripe.svg) A program szerkezete

![A Compose szolgáltatásai, a két kötet és a MariaDB sémái](docs/images/architecture-hu.svg)

| SQL-fájlok | Feladat |
|---|---|
| [01](sql/01-gguf.sql), [07](sql/07-import.sql) | Ellenőrzik a fájldarabokat, feldolgozzák a GGUF metaadatait, és megkeresik a tenzorokat. |
| [02](sql/02-graph.sql), [03](sql/03-cache.sql) | A műveleteket a `gg_op`, a függőségeket a `gg_link` tárolja. Az előkészített súlyok InnoDB-táblákba kerülnek. |
| [04](sql/04-tokenizer.sql), [05](sql/05-transformer.sql), [06](sql/06-executor.sql) | Tokenekre bontják a bemenetet, végrehajtják az előfordított gráfot, majd tokenenként előállítják a választ. A független műveletek párhuzamosan futhatnak, amint minden bemenetük elkészült. |
| [ask](sql/ask.sql), [08](sql/08-shop.sql) | A kérdéshez hozzáadják a tábla- és oszlopneveket, meghívják az `llm()` függvényt, megmutatják az SQL-t, majd átadják a `shop.run_select` eljárásnak. |

### A bolt maradjon képzeletbeli

Külön helyi példányt és mesterséges adatokat használj. A fejlesztői fiók kezeli a modell adatbázisát. A modell a kérdést és a séma neveit kapja meg, a táblák sorait kihagyjuk. A kérdés legfeljebb 500 karakter, a válasz legfeljebb 128 token. A modellt SQLite-ra tanították, így hibás vagy MariaDB-ben érvénytelen SQL-t is írhat. Egy zárolt olvasói fiók jogosultságaival egyetlen korlátozott SELECT futhat. A szűrő többek között kizárja a megjegyzéseket, szövegkonstansokat, allekérdezéseket és tetszőleges függvényhívásokat. A védelem korlátozott. A demót tartsd távol az éles adatbázistól.
