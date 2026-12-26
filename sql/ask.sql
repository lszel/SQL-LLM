-- Run as the model database user. Only shop.run_select executes SQL.
USE gguf;
SET NAMES utf8mb4;
DELIMITER $$
CREATE OR REPLACE FUNCTION sql_prompt(question_s TEXT CHARSET utf8mb4)
RETURNS TEXT CHARSET utf8mb4 READS SQL DATA SQL SECURITY INVOKER
BEGIN
 IF question_s IS NULL OR CHAR_LENGTH(TRIM(question_s)) NOT BETWEEN 1 AND 500
    OR LOCATE('<|',question_s)>0 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected a question of 1..500 characters';
 END IF;
 RETURN CONCAT('### Database Schema',CHAR(10),shop.db_schema(),CHAR(10,10),
               '### Question',CHAR(10),TRIM(question_s),CHAR(10,10),'### SQL Query');
END$$
CREATE OR REPLACE PROCEDURE generate_sql(IN question_s TEXT CHARSET utf8mb4,OUT query_s TEXT)
SQL SECURITY INVOKER
BEGIN
 DECLARE saved_raw,saved_cap INT;
 DECLARE generated TEXT;
 DECLARE EXIT HANDLER FOR SQLEXCEPTION
 BEGIN
   SET @llm_raw=saved_raw,@llm_max_tokens=saved_cap;
   RESIGNAL;
 END;
 SET saved_raw=@llm_raw,saved_cap=@llm_max_tokens;
 IF NOT EXISTS(SELECT 1 FROM gg_model WHERE status='ready' AND digest='111ba3a5fd8301d6926045fd87086eaa4f1804c6c52ea2281f11e5c9862459e8') THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Prepare the pinned Text2SQL model first';
 END IF;
 SET @llm_raw=0,@llm_max_tokens=128,@llm_hit_limit=NULL;
 SET generated=llm(sql_prompt(question_s));
 SET @llm_raw=saved_raw,@llm_max_tokens=saved_cap;
 IF generated IS NULL OR COALESCE(@llm_hit_limit,1) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Incomplete model output';
 END IF;
 SET generated=TRIM(REGEXP_REPLACE(generated,'[[:space:]]+',' '));
 IF LOWER(LEFT(generated,7))='```sql ' AND RIGHT(generated,3)='```' THEN
   SET generated=TRIM(SUBSTR(generated,8,LENGTH(generated)-10));
 END IF;
 IF RIGHT(generated,1)=';' THEN SET generated=RTRIM(LEFT(generated,CHAR_LENGTH(generated)-1)); END IF;
 SET query_s=generated;
END$$
CREATE OR REPLACE PROCEDURE ask_db(IN question_s TEXT CHARSET utf8mb4)
SQL SECURITY INVOKER
BEGIN
 DECLARE query_s TEXT;
 CALL generate_sql(question_s,query_s);
 SELECT query_s AS generated_sql;
 CALL shop.run_select(query_s);
END$$
DELIMITER ;
