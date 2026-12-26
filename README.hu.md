# ![SQL-LLM](docs/images/sql-llm.png)

[English](README.md)

**Megkértem a MariaDB-t, hogy írjon magának egy tárolt eljárást. Aztán megkértem, hogy futtassa is le. A válasz 42 volt.**

A mutatványhoz egy másfél milliárd paraméteres nyelvi modellt futtatok **natívan, SQL-ben, a MariaDB-n belül**. A szöveg tokenekre bontásától az attention mechanizmuson át a következő token kiválasztásáig mindent SQL-rutinok végeznek. Nincs GPU, nincs Python, nincs külön modellszerver.

Az egész három kérdéssel kezdődött.<br>
Mi lenne, ha egy adatbázisban nyelvi modellt futtatnék?<br>
Mi lenne, ha ezzel a modellel SQL-t íratnék?<br>
**És mi lenne, ha az adatbázis így saját magát is átírhatná?**

**Fogd meg a söröm!**

A `SELECT llm(...)` még csak megmutatta, milyen kódot írna a modell. Aztán megírtam a `run_prompt()` eljárást, hogy a MariaDB kérdés nélkül végre is hajtsa, amit a modell kitalál. A hetvenes évek sci-fijeiben nagyjából itt szólal meg az első sziréna.

## ![](docs/images/stripe.svg) A demó SQL-parancsai

A demó két adatbázist hoz létre a MariaDB-ben. A `gguf` tárolja a nyelvi modellt és a futtatásához szükséges SQL-rutinokat. A `shop` egy képzeletbeli webáruház mintaadatbázisa. Ezen próbálhatod ki, hogyan lesz egy hétköznapi kérdésből SQL-lekérdezés és abból konkrét válasz. Saját adatokat nem kell betöltened.

Az `…` helyére írd a kérésedet. Az `@` jellel kezdődő változók csak az adott kapcsolatban élnek.

| Parancs | Hívja a modellt? | Mit csinál? |
|---|:---:|---|
| `SELECT status FROM gg_model;` | Nem | A `ready` állapot jelzi, hogy használhatod a modellt. |
| `SELECT llm('…');` | Igen | Szövegként adja vissza a modell válaszát. |
| `SET @sql = llm('…');` | Igen | Elmenti a választ. A `SELECT @sql;` megmutatja a kódot. |
| `CALL run_generated(@sql);` | Nem | **Végrehajtja** az elmentett SQL-t újragenerálás nélkül. |
| `CALL run_prompt('…');` | Igen | **Azonnal végrehajtja** az újonnan generált SQL-t. |
| `SELECT @llm_last_sql;` | Nem | Megmutatja a legutóbbi `run_prompt()` nyers modellválaszát. |
| `SELECT shop.db_schema();` | Nem | Megmutatja a `shop` adatbázis tábláit és oszlopait. |
| `SELECT sql_prompt('…');` | Nem | Megmutatja, hogyan egészül ki a kérdésed a tábla- és oszlopnevekkel. |
| `CALL generate_sql('…', @query);` | Igen | Az `@query` változóba menti a generált lekérdezést. A `SELECT @query;` megmutatja. |
| `CALL shop.run_select(@query);` | Nem | Ellenőrzi a lekérdezést, és ha engedélyezett, lefuttatja a `shop` adatbázisban. |
| `CALL ask_db('…');` | Igen | Kiírja a generált SQL-t, majd sikeres ellenőrzés után a lekérdezés eredményét. |

**A `run_prompt()` és a `run_generated()` a te jogosultságaiddal futtatja az SQL-t.** A `SELECT` utasításokra vonatkozó biztonsági korlátozások kizárólag az `ask_db()` és a `shop.run_select()` eljárásokra érvényesek.

## ![](docs/images/stripe.svg) Egy mondatból tárolt eljárás

A `SELECT llm(...)` visszaadja a kódot. A `CALL run_prompt(...)` azonnal végre is hajtja. Az alábbi példában a modell írja meg a `double_number` eljárást, a MariaDB pedig létrehozza. Utána egész számokat duplázhatsz vele anélkül, hogy újra megkérdeznéd a modellt.

> **Csak elkülönített, eldobható demóadatbázisban próbáld ki.** A `run_prompt()` jóváhagyás és szűrés nélkül futtatja a modell SQL-jét a te jogosultságaiddal. Egy téves utasítás adatot törölhet.

A demó indítása után a MariaDB parancssorában add ki ezt a két utasítást. A második megmutatja, mit írt a modell az előző hívásnál.

~~~sql
CALL run_prompt('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
SELECT @llm_last_sql;
~~~

A korábbi tesztben a modell erre a kérésre az alábbi kódot adta. A válasz futásonként eltérhet. Ha a `run_prompt()` sikeresen létrehozta az eljárást, ezt a blokkot már ne futtasd le újra.

~~~sql
DELIMITER //
CREATE PROCEDURE double_number(n INTEGER)
BEGIN
    SELECT 2 * n;
END; //
DELIMITER ;
~~~

### A modell megírta. Most már a MariaDB számol.

A `SHOW CREATE` az adatbázisban tárolt definíciót mutatja. Próbáld ki a hívásokat akár egy új kapcsolatból is.

~~~sql
SHOW CREATE PROCEDURE double_number;
CALL double_number(21);
CALL double_number(-3);
CALL double_number(0);
~~~

![MariaDB-kimenet](docs/images/terminal-double-number.svg)

<details>
<summary>Másolható szöveg</summary>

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

Ha ragaszkodsz hozzá, hogy a 21 megduplázásához másfél milliárd paraméter is hozzászóljon, a hívást is megírathatod a modellel.

~~~sql
CALL run_prompt('Call the stored procedure double_number with the integer 21. Return only the CALL statement.');
SELECT @llm_last_sql;
~~~

Ha a modell a `CALL double_number(21);` utasítást írja, az első eredmény a `42`, a második maga az SQL. A hívás után az eljárás megmarad.

![MariaDB-kimenet](docs/images/terminal-prompt-call.svg)

<details>
<summary>Másolható szöveg</summary>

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

### Ha már nincs rá szükséged

A törlés külön kérés. A végén ellenőrizd a MariaDB katalógusában, hogy a `double_number` valóban eltűnt-e. Sikeres törlés után a `remaining` értéke `0`.

~~~sql
CALL run_prompt('Drop the stored procedure double_number. Return only the DROP PROCEDURE statement.');
SELECT @llm_last_sql;
SELECT COUNT(*) AS remaining
FROM information_schema.routines
WHERE routine_schema = 'gguf' AND routine_type = 'PROCEDURE'
  AND routine_name = 'double_number';
~~~

![MariaDB-kimenet](docs/images/terminal-remaining.svg)

<details>
<summary>Másolható szöveg</summary>

~~~text
+-----------+
| remaining |
+-----------+
|         0 |
+-----------+
~~~

</details>

### Ha előbb megnéznéd, mire készül

Mentsd a választ egy változóba. Így pontosan azt a szöveget futtathatod, amit átnéztél. A `run_prompt()` minden híváskor új választ kérne, még akkor is, ha betűre ugyanazt írod be.

~~~sql
SET @sql = llm('Write a MariaDB stored procedure named double_number that takes one integer input n and returns twice its value using SELECT.');
SELECT @sql;
~~~

Csak akkor folytasd ugyanabban a kapcsolatban, ha a kód rendben van, és a `double_number` még nem létezik.

~~~sql
CALL run_generated(@sql);
CALL double_number(21);
~~~

![MariaDB-kimenet](docs/images/terminal-double-21.svg)

<details>
<summary>Másolható szöveg</summary>

~~~text
+-------+
| 2 * n |
+-------+
|    42 |
+-------+
~~~

</details>

## ![](docs/images/stripe.svg) Így próbálhatod ki

A demóhoz Docker, Compose v2 és legalább 25 GB szabad tárhely kell. Windowson a Docker Desktopot Linux-konténerekkel használd. Az InnoDB gyorsítótára alapból 16 GiB. Ha így kevés memória maradna a gépnek, indítás előtt vedd le 3 GiB-ra. Linuxon az `export DECODER_POOL=3G`, PowerShellben a `$env:DECODER_POOL='3G'` paranccsal állíthatod be.

### Docker-parancsok a terminálban

| Parancs | Feladat |
|---|---|
| `docker compose up -d --wait` | Indítás és várakozás a segédkapcsolatokra. |
| `docker compose logs -f workers` | A letöltés és az import követése. |
| `docker compose ps` | A konténerek állapota. |
| `docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf` | Belépés a MariaDB-be. |
| `docker compose down` | Leállítás a kötetek megőrzésével. |

### 1. Indítsd el a demót

A projekt gyökeréből futtasd az alábbi parancsot. Az első indításhoz internetkapcsolat kell.

~~~sh
docker compose up -d --wait
~~~

![Indítás után a decoder és a workers is üzemkész](docs/images/step-1.svg)

Első indításkor a Docker összeállítja a `workers` konténert, a MariaDB pedig létrehozza az SQL-rutinokat, és feltölti a `shop` adatbázist egy képzeletbeli webáruház mintaadataival. Ezeken próbálhatod ki, az `ask_db()` eljárást. Ha például megkérdezed, hány vásárló van, a modell megírja a lekérdezést, a MariaDB pedig lefuttatja. A `workers` egyben letölti az [SLMAgents Text2SQL R1 1.5B Q8_0](https://huggingface.co/slmagents/SLMAgents-Text2SQL-R1-1.5B-GGUF) modellt (1,65 GB), majd ellenőrzi a fájl SHA-256 összegét. A MariaDB beolvassa a súlyokat, felépíti a gyorsítótárat és előfordítja a gráfot.

A modell párhuzamosítható számításai alapértelmezés szerint **16 szálon** futnak. A saját MariaDB-kapcsolatod is részt vesz a számításban, a másik 15 kapcsolatot a `workers` konténer nyitja meg. A `--wait` hatására a Compose megvárja, amíg mind a 15 segédkapcsolat készen áll. Közben egy másik terminálban követheted az előkészítést.

~~~sh
docker compose logs -f workers
~~~

Ha az előkészítés megszakad, futtasd újra a `docker compose up -d --wait` parancsot. Ha a modell már üzemkész, a letöltés és az import kimarad.

### 2. Csatlakozz a MariaDB-hez

A jelszó `local-neural`, hacsak az első indítás előtt nem állítottál be mást a `DB_PASSWORD` változóban. Saját adatbázis-kliensből a `127.0.0.1:3311` címen csatlakozhatsz.

~~~sh
docker compose exec decoder mariadb --default-character-set=utf8mb4 -uneural -p gguf
~~~

![Belépés és a ready állapot ellenőrzése](docs/images/step-2.svg)

A segédkapcsolatok 40 perc után leállnak. Utána a `docker compose up -d --wait` paranccsal indíthatod újra őket.

### 3. Próbáld ki a modellt

Ellenőrizd a modell állapotát. Ha `ready` a válasz, próbáld ki a `double_number` példát. Ha már létezik ilyen eljárás, kezdd a `SHOW CREATE PROCEDURE double_number;` paranccsal.

~~~sql
SELECT status FROM gg_model;
~~~

![MariaDB-kimenet](docs/images/terminal-ready.svg)

<details>
<summary>Másolható szöveg</summary>

~~~text
+--------+
| status |
+--------+
| ready  |
+--------+
~~~

</details>

A végrehajtót a modell nélkül is tesztelheted. A teszt saját, egyedi nevű eljárást hoz létre, kétszer meghívja és törli. A várt eredmények `42`, `-6` és `remaining = 0`. A `double_number` eljárást érintetlenül hagyja.

~~~sql
SOURCE /project/tests/run-prompt.sql
~~~

![MariaDB-kimenet](docs/images/terminal-execution-test.svg)

<details>
<summary>Másolható szöveg</summary>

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

## ![](docs/images/stripe.svg) Hány ügyfele van a boltnak?

A [webáruház mintaadatait](sql/08-shop.sql) a demó az első indításkor tölti be. Az öt táblában vásárlók (`customers`), termékkategóriák (`categories`), termékek (`products`), rendelések (`orders`) és rendelési tételek (`order_items`) szerepelnek. A vásárlók kitaláltak, a bevétel sajnos szintén.

Kérdezd meg az `ask_db()` eljárással, hány vásárló szerepel a `customers` táblában. A modell megkapja a tábla- és oszlopneveket, majd megírja az SQL-t. A `shop.run_select()` ellenőrzi és lefuttatja a lekérdezést. Az eredmény **7 ügyfél**.

~~~sql
CALL ask_db('How many customers are there?');
~~~

![MariaDB-kimenet](docs/images/terminal-ask-db.svg)

<details>
<summary>Másolható szöveg</summary>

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

![A kérdéstől a séma és a modell segítségével a jóváhagyott SELECT eredményéig](docs/images/flow-hu.svg)

A következő tesztek az olvasási jogosultságokat és a modell válaszát ellenőrzik.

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

![MariaDB-kimenet](docs/images/terminal-orders-query.svg)

<details>
<summary>Másolható szöveg</summary>

~~~text
+-----------------------------+
| @query                      |
+-----------------------------+
| SELECT COUNT(*) FROM orders |
+-----------------------------+
~~~

</details>

Nézd át a kapott SQL-t, majd futtasd a `shop.run_select()` eljárással.

~~~sql
CALL shop.run_select(@query);
~~~

![MariaDB-kimenet](docs/images/terminal-orders-count.svg)

<details>
<summary>Másolható szöveg</summary>

~~~text
+----------+
| COUNT(*) |
+----------+
|        7 |
+----------+
~~~

</details>

Megint hét. Béla kétszer rendelt, Gabi egyszer sem. Ha csak a számot ellenőrzöd, a modell a rossz táblát megszámolva is átmehet a vizsgán.

### Leállítás

Lépj ki a MariaDB-ből a `quit` paranccsal, majd a terminálban futtasd a `docker compose down` parancsot. A `model-cache` köteten megmarad a `Text2SQL-Q8_0.gguf` fájl, a `decoder-vector` köteten pedig az előkészített adatbázis. **A `--volumes` kapcsoló mindkettőt törli.**

## ![](docs/images/stripe.svg) A program szerkezete

A `workers` konténer letölti a modellt és megnyitja a segédkapcsolatokat. Az importhoz átmenetileg 16 MiB-os darabokra bontja a fájlt, majd az átalakítás után törli a darabokat. A modell összes számítását a `decoder` konténerben futó MariaDB végzi.

![A Compose szolgáltatásai, a két kötet és a MariaDB sémái](docs/images/architecture-hu.svg)

Az [importáló](sql/07-import.sql) ellenőrzi a fájldarabokat, a [GGUF-olvasó](sql/01-gguf.sql) feldolgozza a metaadatokat. A [gráf](sql/02-graph.sql) műveleteit a `gg_op`, a függőségeket a `gg_link` tábla tárolja. Az [előkészített súlyok](sql/03-cache.sql) InnoDB-táblákba kerülnek.

A [tokenizáló](sql/04-tokenizer.sql) tokenekre bontja a kérdést. A [gráfvégrehajtó](sql/06-executor.sql) a [transzformer](sql/05-transformer.sql) műveleteit a függőségek sorrendjében futtatja. Amint minden szükséges bemenet elkészült, a független műveletek párhuzamosan indulhatnak. A válasz tokenenként áll össze.

A [run_prompt()](sql/run-prompt.sql) az `llm()` válaszát az `@llm_last_sql` változóban tárolja, majd átadja a `run_generated()` eljárásnak. Ez eltávolítja az esetleges Markdown-kódkeretet és a kliensnek szóló `DELIMITER` sorokat. Az `EXECUTE IMMEDIATE` egyetlen teljes SQL-utasítást fogad. A `BEGIN … END` blokkot tartalmazó `CREATE PROCEDURE` is egy utasításnak számít.

### A bolt maradjon képzeletbeli

A `neural` fejlesztői fiók kezeli a modell adatbázisát. Az [ask_db()](sql/ask.sql) a kérdés mellé a tábla- és oszlopneveket adja át a modellnek, a táblák sorait kihagyja. Az `ask_db()` bemenete legfeljebb 500 karakter, a generált SQL legfeljebb 128 token lehet.

A modellt SQLite-ra tanították. Néha a MariaDB visszadobja az SQL-t. A trükkösebb eset az, amikor szó nélkül lefuttatja, és választ kapsz egy egészen más kérdésre.

A [shop.run_select()](sql/08-shop.sql) egy zárolt olvasói fiók jogaival futtat egyetlen `SELECT` utasítást. A szűrő kizárja többek között a megjegyzéseket, a szövegkonstansokat, az allekérdezéseket és az engedélyezett listán kívüli függvényeket. Ez a védelem a demóhoz készült. Használj külön helyi adatbázist, kitalált adatokkal.
