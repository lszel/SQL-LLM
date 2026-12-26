# ![SQL-LLM](docs/images/sql-llm.png)

[English](README.md)

**Egy másfél milliárd paraméteres nyelvi modell natívan, SQL-ben, a MariaDB-n belül.**

Amikor kiadom a `SELECT llm('…');` parancsot, a szöveg tokenekre bontásától a mátrixműveleteken és az attention mechanizmuson át a következő token kiválasztásáig mindent SQL-rutinok végeznek. Nincs GPU, nincs Python, nincs modellszerver. Csak tiszta, natív SQL.

Három kérdést tettem fel magamnak.<br>
Mi lenne, ha egy adatbázisban nyelvi modellt futtatnék?<br>
Mi lenne, ha ezzel a modellel SQL-t íratnék?<br>
**És mi lenne, ha az adatbázis így saját magát is átírhatná?**

Fogd meg a söröm!

A `SELECT llm(...)` hívással megkapom a kódot. A `CALL run_prompt(...)` hívással rá is bízom a MariaDB-re, hogy azonnal futtassa le, amit a modell írt. Így egy kérésből valódi tárolt eljárás születhet, amit később újra meghívhatok. A plakáton látható mérnök valószínűleg itt kezdett aggódni.

## ![](docs/images/stripe.svg) Három kérés, egy tárolt eljárás

**Csak elkülönített, eldobható adatbázisban próbáld ki.** A `run_prompt()` jóváhagyás és műveleti szűrő nélkül, a hívó jogosultságaival futtatja a modell válaszát. Egy félreértett kérés adatvesztést okozhat. Ha előbb át szeretnéd nézni a kódot, használd a `SELECT llm(...)` hívást. A `run_prompt()` új választ generál, így a már ellenőrzött SQL-t inkább közvetlenül futtasd.

Először kérd meg a modellt, hogy írjon egy eljárást, amely összeadja a 17-et és a 25-öt. Sikeres létrehozáskor az eljárás az adatbázisban marad. A 42-re még várni kell.

~~~sql
CALL run_prompt('Write a MariaDB stored procedure named add_numbers with no parameters that returns the sum of 17 and 25 using SELECT.');
~~~

Most kérd az eljárás meghívását. Ezt akár egy új kapcsolatban is megteheted.

~~~sql
CALL run_prompt('Call the stored procedure add_numbers with no arguments. Return only the CALL statement.');
~~~

~~~text
result
42
~~~

A tesztben a modell a `CALL add_numbers();` utasítást írta. A **42** már a tárolt eljárás eredménye. Ha mostantól csak az összegre vagy kíváncsi, az eljárást közvetlenül is meghívhatod. A másfél milliárd paraméter közben kávézhat.

Az utolsó modellválaszt ugyanabban a kapcsolatban így nézheted meg.

~~~sql
SELECT @llm_last_sql;
~~~

**Csak akkor futtasd a következő példát, ha már nincs szükséged az eljárásra.** A demó nem törli automatikusan.

~~~sql
CALL run_prompt('Drop the stored procedure add_numbers. Return only the DROP PROCEDURE statement.');
~~~

A modell minden alkalommal maga írja az SQL-t, így a név és a művelet is eltérhet a kérttől. A [run_generated()](sql/run-prompt.sql) eltávolítja az esetleges Markdown-kódkeretet és a kliensnek szóló `DELIMITER` sorokat. A MariaDB ezután az `EXECUTE IMMEDIATE` utasítással egyetlen teljes SQL-utasítást hajt végre. Egy `BEGIN … END` blokkot tartalmazó `CREATE PROCEDURE` is egy utasításnak számít.

## ![](docs/images/stripe.svg) Ha előbb csak a kódot néznéd meg

Ha csak a 21 kétszeresére vagy kíváncsi, elég egy `SELECT 21 * 2;`. Ha viszont van kéznél másfél milliárd paramétered, kérd meg a modellt, hogy írjon rá egy tárolt eljárást.

~~~sql
SELECT llm('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
~~~

A tesztben a modell elsőre ezt írta.

~~~sql
DELIMITER //
CREATE PROCEDURE double_number(n INTEGER)
BEGIN
    SELECT 2 * n;
END; //
DELIMITER ;
~~~

Az `llm()` szövegként adja vissza a kódot, így az eljárás magától nem jön létre. Ha ki szeretnéd próbálni, előbb nézd át a kapott SQL-t, majd külön tesztadatbázisban futtasd. A fenti kód **változtatás nélkül működött** egy hálózatról leválasztott MariaDB 11.8-as példányban.

~~~sql
CALL double_number(21);  --  42
CALL double_number(-3);  --  -6
CALL double_number(0);   --   0
~~~

## ![](docs/images/stripe.svg) Hány ügyfele van a boltnak?

A demóboltban öt tábla van, a bevétel pedig sajnos éppolyan képzeletbeli, mint a vásárlók. Az `ask_db()` először megmutatja a modell által írt SQL-t. Ha a lekérdezés átmegy az ellenőrzésen, a `shop.run_select()` le is futtatja. A `SELECT` eredménye szerint a boltnak **7 ügyfele van**.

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

## ![](docs/images/stripe.svg) Így próbálhatod ki

A demóhoz Docker, Compose v2 és legalább 25 GB szabad tárhely kell. Windowson a Docker Desktopot Linux-konténerekkel használd. Az InnoDB gyorsítótára alapból 16 GiB. Ha így kevés memória maradna a gépnek, indítás előtt vedd le 3 GiB-ra. Linuxon az `export DECODER_POOL=3G`, PowerShellben a `$env:DECODER_POOL='3G'` paranccsal állíthatod be.

### 1. Indítsd el a demót

A projekt gyökeréből futtasd az alábbi parancsot. Az első indításhoz internetkapcsolat kell.

~~~sh
docker compose up -d --wait
~~~

![Indítás után a decoder és a workers is üzemkész](docs/images/step-1.svg)

Első indításkor a Docker összeállítja a `workers` konténert, a MariaDB pedig létrehozza az SQL-rutinokat és a bolt tábláit. A `workers` egyben letölti az [SLMAgents Text2SQL R1 1.5B Q8_0](https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF) modellt (1,65 GB), majd ellenőrzi a fájl SHA-256 összegét. A MariaDB beolvassa a súlyokat, felépíti a gyorsítótárat és előfordítja a gráfot.

A `--wait` megvárja mind a 15 segédkapcsolatot. Közben egy másik terminálban követheted az előkészítést.

~~~sh
docker compose logs -f workers
~~~

Ha az előkészítés megszakad, futtasd újra a `docker compose up -d --wait` parancsot. Ha a modell már üzemkész, a letöltés és az import kimarad.

### 2. Csatlakozz a MariaDB-hez

A tizenhatodik kapcsolat a tiéd. A jelszó `local-neural`, hacsak az első indítás előtt nem állítottál be mást a `DB_PASSWORD` változóban. Saját adatbázis-kliensből a `127.0.0.1:3311` címen csatlakozhatsz.

~~~sh
docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf
~~~

![Belépés és a ready állapot ellenőrzése](docs/images/step-2.svg)

A segédkapcsolatok 40 perc után leállnak. Utána a `docker compose up -d --wait` paranccsal indíthatod újra őket.

### 3. Próbáld ki a modellt

A MariaDB parancssorában futtasd a `SELECT status FROM gg_model;` lekérdezést. Ha `ready` a válasz, kipróbálhatod a fenti példákat. A végrehajtót modellhívás nélkül is ellenőrizheted. A teszt létrehoz egy saját eljárást, kétszer meghívja, majd törli. A várt eredmények `42`, `-6` és `remaining = 0`.

~~~sql
SOURCE /project/tests/run-prompt.sql
~~~

A bolti demó külön útvonalat használ. Az `ask_db()` csak ellenőrzött `SELECT` utasítást enged át. A `run_prompt()` hívásaira ez a korlátozás nem vonatkozik.

~~~sql
SELECT shop.db_schema();
SOURCE /project/tests/ask-db-guard.sql
SOURCE /project/tests/ask-db.sql
~~~

![Az ask_db kiírja a generált SQL-t, majd a 7-es eredményt](docs/images/step-3.svg)

Az első teszt modellhívás nélkül ellenőrzi a jogosultságokat. Mind a nyolc tiltott kérésnek elutasítást kell kapnia. A második megkérdezi a modelltől, hány ügyfele van a boltnak, majd külön is megszámolja őket. Vesd össze a két számot, és nézd meg a táblanevet is. A következő példából kiderül, miért.

## ![](docs/images/stripe.svg) Hány rendelés érkezett?

Ha futtatás előtt elolvasnád a lekérdezést, hívd meg a `generate_sql()` eljárást. Maradj ugyanabban a munkamenetben, mert az `@query` változó csak ott érhető el.

~~~sql
CALL generate_sql('How many orders are there?', @query);
SELECT @query;
~~~

~~~text
@query
SELECT COUNT(*) FROM orders
~~~

Nézd át a kapott SQL-t, majd futtasd a bolt olvasói jogosultságaival.

~~~sql
CALL shop.run_select(@query);
~~~

~~~text
COUNT(*)
7
~~~

Megint hét. Béla kétszer rendelt, Gabi egyszer sem. Ha csak a számot ellenőrzöd, a modell a rossz táblát megszámolva is átmehet a vizsgán.

### Melyik városban hány ügyfél van?

A következő két, kézzel írt lekérdezéssel a modell nélkül is ellenőrizheted a bolt adatait.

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

A legnagyobb rendelést Anna adta le. Ha viszont összeadod az egyes vásárlók rendeléseit, Béla kerül az élre.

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

A `workers` konténer letölti a modellt és megnyitja a segédkapcsolatokat. Az importhoz átmenetileg 16 MiB-os darabokra bontja a fájlt, majd az átalakítás után törli a darabokat. A modell összes számítását a `decoder` konténerben futó MariaDB végzi.

![A Compose szolgáltatásai, a két kötet és a MariaDB sémái](docs/images/architecture-hu.svg)

Az [importáló](sql/07-import.sql) ellenőrzi a fájldarabokat, a [GGUF-olvasó](sql/01-gguf.sql) feldolgozza a metaadatokat. A [gráf](sql/02-graph.sql) műveleteit a `gg_op`, a függőségeket a `gg_link` tábla tárolja. Az [előkészített súlyok](sql/03-cache.sql) InnoDB-táblákba kerülnek.

A [tokenizáló](sql/04-tokenizer.sql) tokenekre bontja a kérdést. A [gráfvégrehajtó](sql/06-executor.sql) a [transzformer](sql/05-transformer.sql) műveleteit a függőségek sorrendjében futtatja. Amint minden szükséges bemenet elkészült, a független műveletek párhuzamosan indulhatnak. A válasz tokenenként áll össze.

### A bolt maradjon képzeletbeli

A `neural` fejlesztői fiók kezeli a modell adatbázisát. Az [ask_db()](sql/ask.sql) a kérdés mellé a tábla- és oszlopneveket adja át a modellnek, a táblák sorait kihagyja. A bolti kérdés legfeljebb 500 karakter, a generált SQL legfeljebb 128 token lehet.

A modellt SQLite-ra tanították. Néha a MariaDB visszadobja az SQL-t. A trükkösebb eset az, amikor szó nélkül lefuttatja, és választ kapsz egy egészen más kérdésre.

A [shop.run_select()](sql/08-shop.sql) egy zárolt olvasói fiók jogaival futtat egyetlen `SELECT` utasítást. A szűrő kizárja többek között a megjegyzéseket, a szövegkonstansokat, az allekérdezéseket és az engedélyezett listán kívüli függvényeket. Ez a védelem a demóhoz készült. Használj külön helyi adatbázist, kitalált adatokkal.
