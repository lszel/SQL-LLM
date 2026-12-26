USE gguf;
SET NAMES utf8mb4;
DELIMITER $$

-- Trusted local demo only. Execute one statement as the caller.
-- DELIMITER and Markdown fences belong to the client, not the SQL parser.
CREATE OR REPLACE PROCEDURE run_generated(IN source_sql MEDIUMTEXT CHARSET utf8mb4)
SQL SECURITY INVOKER
BEGIN
  DECLARE stmt MEDIUMTEXT CHARSET utf8mb4;
  DECLARE delim VARCHAR(16);
  SET stmt=REGEXP_REPLACE(source_sql,'^[[:space:]]+|[[:space:]]+$','');
  IF LOWER(LEFT(stmt,6))='```sql' AND RIGHT(stmt,3)='```' THEN
    SET stmt=REGEXP_REPLACE(SUBSTR(stmt,7,CHAR_LENGTH(stmt)-9),'^[[:space:]]+|[[:space:]]+$','');
  ELSEIF LEFT(stmt,3)='```' AND RIGHT(stmt,3)='```' THEN
    SET stmt=REGEXP_REPLACE(SUBSTR(stmt,4,CHAR_LENGTH(stmt)-6),'^[[:space:]]+|[[:space:]]+$','');
  END IF;
  IF LOWER(LEFT(stmt,10))='delimiter ' THEN
    SET stmt=REGEXP_REPLACE(stmt,'^.{9}[[:space:]]+','');
    SET delim=REGEXP_SUBSTR(stmt,'^[^[:space:]]{1,16}');
    SET stmt=REGEXP_REPLACE(SUBSTR(stmt,CHAR_LENGTH(delim)+1),
      '(?i)^[[:space:]]+|[[:space:]]+delimiter[[:space:]]+;[[:space:]]*$','');
    IF delim='' OR BINARY RIGHT(stmt,CHAR_LENGTH(delim))<>BINARY delim THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Incomplete DELIMITER wrapper';
    END IF;
    SET stmt=RTRIM(LEFT(stmt,CHAR_LENGTH(stmt)-CHAR_LENGTH(delim)));
  END IF;
  IF stmt IS NULL OR stmt='' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='No SQL returned';
  END IF;
  EXECUTE IMMEDIATE stmt;
END$$

CREATE OR REPLACE PROCEDURE run_prompt(IN prompt_s TEXT CHARSET utf8mb4)
SQL SECURITY INVOKER
BEGIN
  DECLARE previous_cap INT DEFAULT @llm_max_tokens;
  DECLARE previous_raw INT DEFAULT @llm_raw;
  DECLARE generated MEDIUMTEXT CHARSET utf8mb4;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    SET @llm_max_tokens=previous_cap, @llm_raw=previous_raw;
    RESIGNAL;
  END;
  SET @llm_last_sql=NULL, @llm_max_tokens=COALESCE(previous_cap,512),
      @llm_raw=0, @llm_hit_limit=NULL;
  SET generated=llm(prompt_s);
  SET @llm_last_sql=generated;
  SET @llm_max_tokens=previous_cap, @llm_raw=previous_raw;
  IF COALESCE(@llm_hit_limit,1) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Incomplete model output';
  END IF;
  CALL run_generated(generated);
END$$
DELIMITER ;
