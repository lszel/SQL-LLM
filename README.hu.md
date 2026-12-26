# ![SQL-LLM](docs/images/sql-llm.png)

[English](README.md)

**A MariaDB natívan, SQL-ben futtatja a másfél milliárd paraméteres nyelvi modellt.**

Amikor kiadod a `SELECT llm('…');` parancsot, a MariaDB bontja tokenekre a szöveget, végzi a mátrixműveleteket, számítja ki a figyelmi súlyokat és választja ki a következő tokent. A kérdésed az adatbázisban marad. Elég hozzá a CPU. Pythonra és külön modellszerverre sincs szükség.

Három kérdésből indultunk ki.

Mi lenne, ha maga az adatbázis futtatna egy nyelvi modellt?

Mi lenne, ha ezzel a modellel SQL-t íratnánk?

**És mi lenne, ha az adatbázis így saját magát is átírhatná?**

Az első kettő már működik. A harmadiknál a plakáton a mérnök felemelte mindkét kezét. A gépelés folytatódott.

## ![](docs/images/stripe.svg) Tárolt eljárás egyetlen SELECT-ből

A `SELECT 21 * 2;` túl egyszerű lett volna. Megkértük hát a modellt, hogy írjon egy tárolt eljárást, ami megdupláz egy egész számot.

~~~sql
SELECT llm('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
~~~

A modell első válasza így nézett ki.

~~~sql
DELIMITER //
CREATE PROCEDURE double_number(n INTEGER)
BEGIN
    SELECT 2 * n;
END; //
DELIMITER ;
~~~

Az `llm()` szöveget ad vissza. Átnéztük a kódot, majd **változtatás nélkül** létrehoztuk az eljárást egy hálózatról leválasztott MariaDB 11.8-as tesztpéldányban. Három számmal próbáltuk ki.

| Meghívás | Eredmény |
|---|---:|
| `CALL double_number(21);` | 42 |
| `CALL double_number(-3);` | -6 |
| `CALL double_number(0);` | 0 |

A saját kódját egyelőre csak a plakáton írja át az adatbázis. A demóban te döntöd el, mit futtatsz a kapott szövegből.

## ![](docs/images/stripe.svg) Hány ügyfelünk van?

A demóhoz nyitottunk egy boltot is. Öt táblája van, a vásárlói kitaláltak, a bevételt sajnos nem lehet felvenni.

Az `ask_db()` megmutatja, milyen SQL-t írt a modell. Ha a lekérdezés átmegy az ellenőrzésen, a `shop.run_select()` le is futtatja a boltban. Nálunk a `SELECT` eredménye **7 ügyfél** volt.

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

Docker, Compose v2 és legalább 25 GB szabad tárhely kell hozzá. Windowson a Docker Desktopot Linux-konténerekkel használd.

Az InnoDB gyorsítótára alapból 16 GiB, és a gépnek ezen felül is kell szabad memória. Ha szűkös a hely, indítás előtt vedd le 3 GiB-ra. Linuxon az `export DECODER_POOL=3G`, PowerShellben a `$env:DECODER_POOL='3G'` paranccsal állíthatod be.

### 1. A demó indítása

A projekt gyökerében add ki ezt a parancsot. Az első indításhoz internetkapcsolat kell.

~~~sh
docker compose up -d --wait
~~~

![Indítás után a decoder és a workers is üzemkész](docs/images/step-1.svg)

Első indításkor a Docker összeállítja a `workers` konténert, a MariaDB pedig létrehozza az SQL-rutinokat és a bolt öt tábláját. A `workers` egyben letölti az [SLMAgents Text2SQL R1 1.5B Q8_0](https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF) modellt (1,65 GB), majd ellenőrzi a fájl SHA-256 összegét.

A MariaDB ekkor olvassa be a súlyokat, építi fel a gyorsítótárat és fordítja le a gráfot. A `--wait` megvárja mind a 15 segédkapcsolatot. Ha kíváncsi vagy, hol tart az előkészítés, egy másik terminálban nézz bele a naplóba.

~~~sh
docker compose logs -f workers
~~~

Ha megszakad az előkészítés, indítsd újra a `docker compose up -d --wait` paranccsal. Ha a modell már üzemkész, a letöltés és az import kimarad.

### 2. Csatlakozz a MariaDB-hez

A tizenhatodik kapcsolat a tiéd. A jelszó `local-neural`, hacsak az első indítás előtt nem adtál meg mást a `DB_PASSWORD` változóban. Saját adatbázis-kliensből a `127.0.0.1:3311` címen éred el a szervert.

~~~sh
docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf
~~~

![Belépés és a ready állapot ellenőrzése](docs/images/step-2.svg)

A segédkapcsolatok 40 perc után leállnak. Utána a `docker compose up -d --wait` paranccsal indíthatod újra őket.

### 3. Adj munkát a modellnek

A MariaDB parancssorában futtasd a `SELECT status FROM gg_model;` lekérdezést. Ha `ready` a válasz, próbáld ki a fenti `SELECT llm(...)` példát. A modell most is szöveget ad vissza, így a `double_number` eljárás magától nem jön létre.

A bolti demóhoz először nézd meg, milyen táblákat lát a modell, majd futtasd a két tesztet.

~~~sql
SELECT shop.db_schema();
SOURCE /project/tests/ask-db-guard.sql
SOURCE /project/tests/ask-db.sql
~~~

![Az ask_db kiírja a generált SQL-t, majd a 7-es eredményt](docs/images/step-3.svg)

Az első teszt modellhívás nélkül ellenőrzi a hozzáférést. Nyolc tiltott kérésből mind a nyolcat el kell utasítania. A második megkérdezi a modelltől, hány ügyfelünk van, majd külön is megszámolja őket. Vesd össze a két eredményt, és nézd meg a táblanevet is. A következő példából kiderül, miért.

## ![](docs/images/stripe.svg) További lekérdezések és eredmények

### Hány rendelés van?

Ha futtatás előtt elolvasnád a lekérdezést, hívd meg a `generate_sql()` eljárást. Az `@query` változó csak az aktuális kapcsolatban él, így a következő lépésekhez maradj ugyanabban a munkamenetben.

~~~sql
CALL generate_sql('How many orders are there?', @query);
SELECT @query;
~~~

~~~text
@query
SELECT COUNT(*) FROM orders
~~~

Mi ezt a lekérdezést kaptuk. Nézd át a sajátodat, majd futtasd a bolt olvasói jogosultságaival.

~~~sql
CALL shop.run_select(@query);
~~~

~~~text
COUNT(*)
7
~~~

Megint hét. Béla kétszer rendelt, Gabi egyszer sem. Ha a modell véletlenül az ügyfeleket számolja meg a rendelések helyett, hibátlan eredménnyel bukik meg a vizsgán.

### Melyik városban hány ügyfél van?

A következő két lekérdezést kézzel írtuk. Ezekkel a modell nélkül is ellenőrizheted a bolt adatait.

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

Anna adta le a legnagyobb rendelést, mégis Béla vezet. A `SUM()` mindkét vásárlását beszámítja.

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

Lépj ki a MariaDB-ből a `quit` paranccsal, majd a terminálban futtasd a `docker compose down` parancsot. A `model-cache` köteten megmarad a `Text2SQL-Q8_0.gguf` fájl, a `decoder-vector` köteten pedig az előkészített adatbázis. **A `--volumes` kapcsoló mindkettőt törli.**

## ![](docs/images/stripe.svg) A program szerkezete

A `workers` letölti a modellt, az importhoz átmenetileg 16 MiB-os darabokra bontja, majd az átalakítás után törli a darabokat. A segédkapcsolatokat is innen indítjuk. A számításokat végig a `decoder` konténerben futó MariaDB végzi.

![A Compose szolgáltatásai, a két kötet és a MariaDB sémái](docs/images/architecture-hu.svg)

| SQL-fájlok | Feladat |
|---|---|
| [01](sql/01-gguf.sql), [07](sql/07-import.sql) | Ellenőrzik a fájldarabokat, feldolgozzák a GGUF metaadatait, és megkeresik a tenzorokat. |
| [02](sql/02-graph.sql), [03](sql/03-cache.sql) | A műveleteket a `gg_op`, a függőségeket a `gg_link` tárolja. Az előkészített súlyok InnoDB-táblákba kerülnek. |
| [04](sql/04-tokenizer.sql), [05](sql/05-transformer.sql), [06](sql/06-executor.sql) | Tokenekre bontják a bemenetet, végrehajtják az előfordított gráfot, majd tokenenként előállítják a választ. A független műveletek párhuzamosan futhatnak, amint minden bemenetük elkészült. |
| [ask](sql/ask.sql), [08](sql/08-shop.sql) | A kérdéshez hozzáadják a tábla- és oszlopneveket, meghívják az `llm()` függvényt, megmutatják az SQL-t, majd átadják a `shop.run_select` eljárásnak. |

### A bolt maradjon képzeletbeli

A `neural` fejlesztői fiók kezeli a modell adatbázisát. A bolti kérdéshez az `ask_db()` a táblák és oszlopok nevét mellékeli, a vásárlók adatait kihagyja. A kérdés legfeljebb 500 karakter, a generált SQL legfeljebb 128 token lehet.

A modellt SQLite-ra tanították. Előfordulhat, hogy a MariaDB nem érti a válaszát, vagy érti, de a lekérdezés rossz sorokat ad vissza.

A `shop.run_select()` egy zárolt olvasói fiók jogaival futtat egyetlen `SELECT` utasítást. A szűrő kizárja például a megjegyzéseket, a szövegkonstansokat, az allekérdezéseket és az engedélyezett listán kívüli függvényeket. Ez a védelem a demóhoz készült. Használj külön helyi adatbázist, kitalált adatokkal.
