-- One model per empty database. The ordered SHA-256 list is supplied by
-- the operator. gg_model.digest identifies that manifest for generic imports.
DELIMITER $$
CREATE OR REPLACE PROCEDURE gg_stage_parts(IN hashes JSON)
SQL SECURITY INVOKER
BEGIN
 DECLARE i,n INT DEFAULT 0;
 DECLARE b LONGBLOB;
 DECLARE expected_hash VARCHAR(128);
 DECLARE manifest CHAR(64);
 IF @@in_transaction OR @@autocommit=0 OR hashes IS NULL OR JSON_TYPE(hashes)<>'ARRAY'
    OR JSON_LENGTH(hashes) NOT BETWEEN 1 AND 10000 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected ordered GGUF part checksums and autocommit';
 END IF;
 SET n=JSON_LENGTH(hashes),manifest=SHA2(JSON_COMPACT(hashes),256);
 IF EXISTS(SELECT 1 FROM gg_model WHERE digest<>manifest OR status<>'loading')
    OR (NOT EXISTS(SELECT 1 FROM gg_model) AND EXISTS(SELECT 1 FROM gg_chunk)) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Use a separate empty database for each model';
 END IF;
 INSERT IGNORE INTO gg_model(id,digest,size_bytes) VALUES(1,manifest,0);
 WHILE i<n DO
   SET expected_hash=JSON_UNQUOTE(JSON_EXTRACT(hashes,CONCAT('$[',i,']')));
   IF expected_hash IS NULL OR expected_hash NOT REGEXP '^[0-9A-Fa-f]{64}$' THEN
     SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid part checksum';
   END IF;
   IF NOT EXISTS(SELECT 1 FROM gg_chunk WHERE part=i AND digest=LOWER(expected_hash)) THEN
     SET b=gg_read_part(i);
     IF b IS NULL OR LENGTH(b) NOT BETWEEN 1 AND 16777216 OR (i+1<n AND LENGTH(b)<>16777216)
        OR SHA2(b,256)<>LOWER(expected_hash) THEN
       SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Missing or corrupt GGUF part';
     END IF;
     INSERT INTO gg_chunk VALUES(i,b,LOWER(expected_hash));
   END IF;
   SET i=i+1;
 END WHILE;
 UPDATE gg_model SET size_bytes=(SELECT SUM(LENGTH(payload)) FROM gg_chunk) WHERE id=1;
END$$

CREATE OR REPLACE PROCEDURE gg_convert()
SQL SECURITY INVOKER
BEGIN
 DECLARE bytes_n BIGINT;
 IF @@in_transaction OR @@autocommit=0 OR EXISTS(SELECT 1 FROM gg_op)
    OR EXISTS(SELECT 1 FROM gg_tensor) OR EXISTS(SELECT 1 FROM gg_meta)
    OR EXISTS(SELECT 1 FROM gg_vocab) OR EXISTS(SELECT 1 FROM llm_mat) OR EXISTS(SELECT 1 FROM llm_small) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Conversion requires fresh tables and autocommit';
 END IF;
 SET bytes_n=(SELECT size_bytes FROM gg_model WHERE id=1 AND status='loading');
 IF bytes_n IS NULL OR bytes_n<24 OR (SELECT COUNT(*) FROM gg_chunk)<>CEIL(bytes_n/16777216)
    OR EXISTS(SELECT 1 FROM gg_chunk WHERE part<0 OR part*16777216>=bytes_n
      OR LENGTH(payload)<>LEAST(16777216,bytes_n-part*16777216) OR SHA2(payload,256)<>digest) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Incomplete GGUF data';
 END IF;
 BEGIN
   DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
   START TRANSACTION;
   CALL gg_index();
   CALL gg_decoder();
   COMMIT;
 END;
END$$
DELIMITER ;
