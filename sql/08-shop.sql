-- Isolated example schema. Install as administrator on a fresh demo server.
CREATE DATABASE shop CHARACTER SET utf8mb4;
USE shop;
CREATE TABLE customers(id INT PRIMARY KEY,name VARCHAR(64) NOT NULL,city VARCHAR(40) NOT NULL) ENGINE=InnoDB;
CREATE TABLE categories(id INT PRIMARY KEY,name VARCHAR(64) NOT NULL) ENGINE=InnoDB;
CREATE TABLE products(id INT PRIMARY KEY,name VARCHAR(64) NOT NULL,category_id INT REFERENCES categories(id),price DECIMAL(10,2) NOT NULL) ENGINE=InnoDB;
CREATE TABLE orders(id INT PRIMARY KEY,customer_id INT REFERENCES customers(id),amount DECIMAL(10,2) NOT NULL,order_date DATE NOT NULL) ENGINE=InnoDB;
CREATE TABLE order_items(order_id INT REFERENCES orders(id),product_id INT REFERENCES products(id),quantity INT NOT NULL,PRIMARY KEY(order_id,product_id)) ENGINE=InnoDB;
INSERT INTO customers VALUES(1,'Anna','Budapest'),(2,'Bela','Szeged'),(3,'Csilla','Budapest'),(4,'David','Pecs'),(5,'Eszter','Gyor'),(6,'Ferenc','Szeged'),(7,'Gabi','Eger');
INSERT INTO categories VALUES(10,'Books'),(20,'Electronics');
INSERT INTO products VALUES(30,'SQL book',10,25),(31,'Keyboard',20,50),(32,'Monitor',20,200);
INSERT INTO orders VALUES(101,1,250,'2025-01-03'),(102,2,75,'2025-01-04'),(103,3,200,'2025-02-01'),(104,4,50,'2025-02-02'),(105,5,100,'2025-02-03'),(106,6,25,'2025-02-04'),(107,2,200,'2025-03-01');
INSERT INTO order_items VALUES(101,31,1),(101,32,1),(102,30,1),(102,31,1),(103,32,1),(104,31,1),(105,31,2),(106,30,1),(107,32,1);
CREATE USER 'shop_reader'@'localhost' ACCOUNT LOCK;
GRANT SELECT ON shop.* TO 'shop_reader'@'localhost';
-- Only a small ASCII SELECT subset. Restrict names as well as operations.
DELIMITER $$
CREATE DEFINER='shop_reader'@'localhost' PROCEDURE run_select(IN statement_s TEXT)
SQL SECURITY DEFINER
BEGIN
 DECLARE rest_s,word_s TEXT;
 DECLARE depth_n,from_n INT DEFAULT 0;
 SET rest_s=LOWER(TRIM(statement_s));
 IF rest_s IS NULL OR LENGTH(rest_s)>2048 OR LEFT(rest_s,7)<>'select '
    OR BINARY rest_s REGEXP '[^a-z0-9_ ,.*()=<>+]' THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Only simple SELECT queries are allowed';
 END IF;
 SET rest_s=TRIM(SUBSTR(rest_s,8));
 WHILE LENGTH(rest_s)>0 DO
   SET word_s=REGEXP_SUBSTR(rest_s,'^[a-z0-9_]+|^.');
   SET rest_s=LTRIM(SUBSTR(rest_s,LENGTH(word_s)+1));
   IF word_s='(' THEN SET depth_n=depth_n+1;
   ELSEIF word_s=')' THEN SET depth_n=depth_n-1;
   ELSEIF word_s='from' THEN SET from_n=from_n+1;
   ELSEIF word_s REGEXP '^[a-z_]' AND word_s NOT IN (
     'customers','categories','products','orders','order_items','id','name','city','category_id','price',
     'customer_id','amount','order_date','order_id','product_id','quantity','as','and','or','is','null','not',
     'sum','count','min','max','avg','distinct','group','by','having','where','inner','left','join','on','order',
     'limit','asc','desc','c','o','oi','p','cat','t1','t2','t3','t4','t5','total','revenue','total_revenue',
     'total_amount','total_spent','customer_name','customer_count','order_count','total_orders','total_customers'
   ) THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unsupported SQL identifier or keyword';
   ELSEIF word_s REGEXP '^[0-9]' AND word_s NOT REGEXP '^[0-9]+$' THEN
     SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid numeric literal';
   END IF;
   IF depth_n<0 OR depth_n>8 OR (LEFT(rest_s,1)='(' AND word_s NOT IN ('avg','sum','count','min','max','where','and','or','on','having','(')) THEN
     SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unsupported function or nesting';
   END IF;
 END WHILE;
 IF depth_n<>0 OR from_n<>1 THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected one FROM clause'; END IF;
 SET STATEMENT max_statement_time=2, sql_select_limit=100 FOR EXECUTE IMMEDIATE statement_s;
END$$
CREATE DEFINER='shop_reader'@'localhost' FUNCTION db_schema() RETURNS TEXT
READS SQL DATA SQL SECURITY DEFINER
BEGIN
 RETURN (SELECT GROUP_CONCAT(CONCAT(table_name,'(',cols,')') ORDER BY table_name SEPARATOR '; ') FROM
   (SELECT table_name,GROUP_CONCAT(column_name ORDER BY ordinal_position) cols
    FROM information_schema.columns WHERE table_schema='shop' GROUP BY table_name) tables_s);
END$$
DELIMITER ;
GRANT EXECUTE ON PROCEDURE shop.run_select TO 'shop_reader'@'localhost';
GRANT EXECUTE ON FUNCTION shop.db_schema TO 'shop_reader'@'localhost';
GRANT EXECUTE ON PROCEDURE shop.run_select TO 'neural'@'%';
GRANT EXECUTE ON FUNCTION shop.db_schema TO 'neural'@'%';
USE gguf;
