# ![SQL-LLM](docs/images/sql-llm.png)

[English](README.md)

**Egy másfél milliárd paraméteres nyelvi modellt futtatok natívan, SQL-ben, a MariaDB-n belül.** Amikor kiadom a `SELECT llm('…');` parancsot, a szöveg tokenekre bontásától a mátrixműveleteken és a figyelmi súlyok kiszámításán át a következő token kiválasztásáig mindent SQL-rutinokra bízok. A kérdésem az adatbázisban marad. Az egészet CPU-n futtatom, Python, GPU és külön modellszerver nélkül.

Mi lenne, ha egy adatbázisban nyelvi modellt futtatnék? Mi lenne, ha ezzel a modellel SQL-t íratnék? **És mi lenne, ha az adatbázis így saját magát is átírhatná?**

Az első kettőt megcsináltam. A harmadikhoz egyelőre csak a filmplakát készült el. A mérnök már mindkét kezét felemelte, de a gépelés folytatódik.

## ![](docs/images/stripe.svg) Tárolt eljárás egyetlen SELECT-ből

A `SELECT 21 * 2;` túl egyszerű lett volna. Inkább megkértem a modellt, hogy írjon egy tárolt eljárást, ami megdupláz egy egész számot.

~~~sql
SELECT llm('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
~~~

Elsőre ezt kaptam.

~~~sql
DELIMITER //
CREATE PROCEDURE double_number(n INTEGER)
BEGIN
    SELECT 2 * n;
END; //
DELIMITER ;
~~~

Az `llm()` szöveget ad vissza, így én döntöm el, mit futtatok belőle. Átnéztem a kódot, majd **változtatás nélkül** létrehoztam az eljárást egy hálózatról leválasztott MariaDB 11.8-as tesztpéldányban. Három számmal próbáltam ki.

| Meghívás | Eredmény |
|---|---:|

| `CALL double_number(-3);` | -6 |
| `CALL double_number(0);` | 0 |

## ![](docs/images/stripe.svg) Hány ügyfelem van?

A demóhoz nyitottam egy boltot. Öt táblám van, hét ügyfelem, és a bevétel sajnos éppolyan képzeletbeli, mint a vásárlók. Az `ask_db()` hívással először a modell által írt SQL-t kapom meg. Ha a lekérdezés átmegy az ellenőrzésen, a `shop.run_select()` le is futtatja. A `SELECT` eredménye tényleg **7 ügyfél**.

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

## ![](docs/images/stripe.svg) Így indítom el a demót

Dockert és Compose v2-t használok, és legalább 25 GB szabad tárhellyel számolok. Windowson a Docker Desktopot Linux-konténerekkel futtatom. Az InnoDB gyorsítótárát alapból 16 GiB-ra állítottam. Ha ennyi mellett már nem maradna elég memória a gépnek, indítás előtt Linuxon az `export DECODER_POOL=3G`, PowerShellben a `$env:DECODER_POOL='3G'` paranccsal veszem le 3 GiB-ra.

A projekt gyökeréből indítom az egészet. Első alkalommal internetkapcsolat is kell hozzá.

~~~sh
docker compose up -d --wait
~~~

![Indítás után a decoder és a workers is üzemkész](docs/images/step-1.svg)

Első indításkor a Docker összeállítja a `workers` konténert, a MariaDB pedig létrehozza az SQL-rutinokat és a bolt tábláit. A `workers` egyben letölti az [SLMAgents Text2SQL R1 1.5B Q8_0](https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF) modellt (1,65 GB), majd ellenőrzi a fájl SHA-256 összegét. A MariaDB beolvassa a súlyokat, felépíti a gyorsítótárat és előfordítja a gráfot. Amíg a `--wait` a 15 segédkapcsolatra vár, egy másik terminálban megnézhetem, hol tart az előkészítés.

~~~sh
docker compose logs -f workers
~~~

Ha az előkészítés megszakad, újra kiadom a `docker compose up -d --wait` parancsot. A kész modellt a következő indításkor már nem kell újra letöltenem és importálnom.

A tizenhatodik kapcsolat az enyém. Az alapértelmezett jelszó `local-neural`. Ha mást szeretnék, az első indítás előtt beállítom a `DB_PASSWORD` változót. Saját adatbázis-kliensből a `127.0.0.1:3311` címen csatlakozom.

~~~sh
docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf
~~~

![Belépés és a ready állapot ellenőrzése](docs/images/step-2.svg)

A segédkapcsolatok 40 perc után leállnak. Ilyenkor a `docker compose up -d --wait` paranccsal indítom újra őket.

A MariaDB parancssorában a `SELECT status FROM gg_model;` lekérdezéssel ellenőrzöm a modell állapotát. Ha `ready` a válasz, már futtathatom a fenti `SELECT llm(...)` példát. A bolti demónál először megnézem a sémát, aztán lefuttatom a két tesztet.

~~~sql
SELECT shop.db_schema();
SOURCE /project/tests/ask-db-guard.sql
SOURCE /project/tests/ask-db.sql
~~~

![Az ask_db kiírja a generált SQL-t, majd a 7-es eredményt](docs/images/step-3.svg)

Az első teszttel a jogosultságokat ellenőrzöm, modellhívás nélkül. Nyolc tiltott kérésből nyolc elutasítást várok. A másodikkal megkérdezem a modelltől, hány ügyfelem van, aztán egy külön lekérdezéssel is megszámolom őket. A két szám mellett a táblanevet is megnézem.

## ![](docs/images/stripe.svg) Hány rendelésem van?

Ha futtatás előtt el szeretném olvasni a lekérdezést, a `generate_sql()` eljárást hívom meg. Ugyanabban a munkamenetben maradok, mert az `@query` változót csak ott érem el.

~~~sql
CALL generate_sql('How many orders are there?', @query);
SELECT @query;
~~~

~~~text
@query
SELECT COUNT(*) FROM orders
~~~

Miután átnéztem az SQL-t, a bolt olvasói jogosultságaival futtatom.

~~~sql
CALL shop.run_select(@query);
~~~

~~~text
COUNT(*)
7
~~~

Megint hét. Béla kétszer rendelt, Gabi egyszer sem. Ha véletlenül az ügyfeleket számolom meg a rendelések helyett, hibátlan eredménnyel bukom meg a vizsgán.

### Melyik városban hány ügyfél van?

A következő két lekérdezést kézzel írtam. Ezekkel a modell nélkül is ellenőrizhetem a bolt adatait.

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

Ha csak a legnagyobb rendelést nézném, Annát hoznám ki győztesnek. Ha összeadom a vásárlásokat, Béla nyer.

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

A `quit` paranccsal kilépek a MariaDB-ből, majd a terminálban kiadom a `docker compose down` parancsot. A `model-cache` köteten megmarad a `Text2SQL-Q8_0.gguf` fájl, a `decoder-vector` köteten pedig az előkészített adatbázis. A `--volumes` kapcsolóval mindkettőt törölném.

## ![](docs/images/stripe.svg) A program szerkezete

A `workers` konténerrel töltöm le a modellt és indítom el a segédkapcsolatokat. Az importhoz átmenetileg 16 MiB-os darabokra bontom a fájlt, majd az átalakítás után törlöm a darabokat. A modell összes számítását a `decoder` konténerben futó MariaDB-re bízom.

![A Compose szolgáltatásai, a két kötet és a MariaDB sémái](docs/images/architecture-hu.svg)

Az [importáláskor](sql/07-import.sql) ellenőrzöm a fájldarabokat, majd a [GGUF beolvasásakor](sql/01-gguf.sql) feldolgozom a metaadatokat. A [gráf](sql/02-graph.sql) műveleteit a `gg_op`, a függőségeket a `gg_link` táblában tárolom. A [súlyokat](sql/03-cache.sql) InnoDB-táblákban készítem elő.

A [tokenizálóval](sql/04-tokenizer.sql) felbontom a kérdést, majd a [transzformer](sql/05-transformer.sql) és a [gráfvégrehajtó](sql/06-executor.sql) segítségével tokenenként állítom elő a választ. A független műveleteket párhuzamosan indítom, amint minden bemenetük elkészült.

### Miért maradok a képzeletbeli boltnál?

A `neural` fiókkal a modell adatbázisát kezelem. Az [ask_db()](sql/ask.sql) hívásakor a kérdés mellé csak a tábla- és oszlopneveket adom át a modellnek. A bolti kérdést 500 karakterre, a generált SQL-t 128 tokenre korlátoztam.

A modellt SQLite-ra tanították. Néha a MariaDB visszadobja az SQL-t. Jobban aggaszt, amikor szó nélkül lefuttatja, és választ kapok egy egészen más kérdésre.

A [shop.run_select()](sql/08-shop.sql) eljárással egyetlen `SELECT` utasítást engedek futtatni egy zárolt olvasói fiók jogaival. Kiszűröm többek között a megjegyzéseket, a szövegkonstansokat, az allekérdezéseket és az engedélyezett listán kívüli függvényeket. Ezeket a korlátokat a demóhoz terveztem. Éles adatbázisra nem kötném rá.
