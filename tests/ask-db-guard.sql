-- Fresh connection as neural. No LLM inference needed.
DELIMITER $$
BEGIN NOT ATOMIC
 DECLARE blocked INT DEFAULT 0;
 DECLARE denied BOOLEAN DEFAULT FALSE;
 BEGIN
   DECLARE CONTINUE HANDLER FOR 1142 SET denied=TRUE;
   SELECT COUNT(*) INTO @unused FROM shop.customers;
 END;
 IF NOT denied THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Demo caller has direct table access'; END IF;
 BEGIN
   DECLARE CONTINUE HANDLER FOR SQLSTATE '45000' SET blocked=blocked+1;
   CALL shop.run_select('SHOW TABLES');
   CALL shop.run_select('SELECT 1; SELECT 2');
   CALL shop.run_select('SELECT * FROM gguf.gg_model');
   CALL shop.run_select('SELECT * FROM customers UNION SELECT * FROM customers');
   CALL shop.run_select('SELECT (SELECT 1) FROM customers');
   CALL shop.run_select('SELECT * FROM customers /* note */');
   CALL shop.run_select('SELECT ABS(id) FROM customers');
   CALL shop.run_select(NULL);
 END;
 IF blocked<>8 THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unexpected validation result'; END IF;
 SELECT blocked AS rejected,shop.db_schema() AS visible_schema;
END$$
DELIMITER ;
CALL shop.run_select('SELECT COUNT(*) FROM customers');
CALL shop.run_select('SELECT c.name, SUM(o.amount) AS revenue FROM customers c JOIN orders o ON o.customer_id=c.id GROUP BY c.id,c.name ORDER BY revenue DESC LIMIT 5');
