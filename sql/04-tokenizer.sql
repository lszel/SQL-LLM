SET NAMES utf8mb4;
CREATE TABLE IF NOT EXISTS llm_octet(b SMALLINT PRIMARY KEY, glyph VARBINARY(4) UNIQUE);
CREATE TABLE IF NOT EXISTS llm_merge(
 lhs VARBINARY(256), rhs VARBINARY(256), priority_n INT,
 PRIMARY KEY(lhs,rhs)) ENGINE=InnoDB;
DELIMITER $$
CREATE OR REPLACE PROCEDURE llm_dictionary()
BEGIN
 DECLARE i,n,p,sz,cut INT DEFAULT 0;
 DECLARE data_m LONGBLOB;
 DECLARE pair_b VARBINARY(512);
 -- GPT-2 reversible byte alphabet, including whitespace and UTF-8 bytes.
 REPLACE INTO llm_octet SELECT seq,CONVERT(CONVERT(UNHEX(LPAD(HEX(IF(visible,seq,255+SUM(NOT visible)
   OVER(ORDER BY seq))),8,'0')) USING utf32) USING utf8mb4)
 FROM (SELECT seq,(seq BETWEEN 33 AND 126 OR seq BETWEEN 161 AND 172 OR seq>=174) visible
       FROM seq_0_to_255) alphabet;
 SELECT gg_bytes(pos,nbytes),items INTO data_m,n FROM gg_meta WHERE k='tokenizer.ggml.merges';
 WHILE i<n DO
   SET sz=gg_uint(SUBSTR(data_m,p+1,8)),p=p+8,pair_b=SUBSTR(data_m,p+1,sz),cut=LOCATE(0x20,pair_b);
   IF cut<2 THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Malformed BPE pair'; END IF;
   REPLACE INTO llm_merge VALUES(LEFT(pair_b,cut-1),SUBSTR(pair_b,cut+1),i);
   SET p=p+sz,i=i+1;
 END WHILE;
END$$
DELIMITER ;
DELIMITER $$
CREATE OR REPLACE FUNCTION llm_tokenize(prompt MEDIUMTEXT CHARSET utf8mb4)
RETURNS MEDIUMBLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE piece_s MEDIUMTEXT CHARSET utf8mb4;
 DECLARE raw_b,ids,prev_b,piece_ids MEDIUMBLOB DEFAULT '';
 DECLARE idx,successor,off_n INT;
 DECLARE profile_n VARCHAR(64) DEFAULT (SELECT txt FROM gg_meta WHERE k='tokenizer.ggml.pre');
 DECLARE limit_n INT DEFAULT (SELECT context_n FROM gg_settings);
 DECLARE re TEXT DEFAULT "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+";
 -- SmolLM isolates each digit before GPT-2 byte-level splitting.
 IF profile_n='smollm' THEN
   SET re="(?-i:'s|'t|'re|'ve|'m|'ll|'d)| ?\\p{L}+|\\p{N}| ?[^\\s\\p{L}\\p{N}]+|\\s+(?!\\S)|\\s+";
 ELSEIF NOT (profile_n <=> 'qwen2') THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unsupported BPE pre-tokenizer';
 END IF;
 IF prompt IS NULL OR LENGTH(prompt) NOT BETWEEN 1 AND 4194304 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Empty input or prompt exceeds model context';
 END IF;
 DROP TEMPORARY TABLE IF EXISTS llm_bpe;
 CREATE TEMPORARY TABLE llm_bpe (i INT PRIMARY KEY, sym VARBINARY(256),nxt INT) ENGINE=InnoDB;
 WHILE LENGTH(prompt)>0 DO
   SET piece_s=REGEXP_SUBSTR(prompt,re);
   IF LENGTH(piece_s)=0 THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Cannot tokenize'; END IF;
   SET prompt=SUBSTRING(prompt,CHAR_LENGTH(piece_s)+1),raw_b=piece_s;
   IF raw_b<>prev_b THEN
     SET prev_b=raw_b,off_n=0;
     DELETE FROM llm_bpe;
     WHILE off_n<LENGTH(raw_b) DO
       INSERT INTO llm_bpe SELECT off_n+seq,glyph,off_n+seq+1 FROM seq_1_to_4096
         JOIN llm_octet ON b=ASCII(SUBSTR(raw_b,off_n+seq,1)) WHERE off_n+seq<=LENGTH(raw_b);
       SET off_n=off_n+4096;
     END WHILE;
     merges: LOOP
       SET idx=(SELECT a.i FROM llm_bpe a JOIN llm_bpe b ON b.i=a.nxt
         JOIN llm_merge m ON m.lhs=a.sym AND m.rhs=b.sym ORDER BY m.priority_n,a.i LIMIT 1);
       IF idx IS NULL THEN LEAVE merges; END IF;
       SET successor=(SELECT nxt FROM llm_bpe WHERE i=idx);
       UPDATE llm_bpe a JOIN llm_bpe b ON b.i=a.nxt SET a.sym=CONCAT(a.sym,b.sym),a.nxt=b.nxt WHERE a.i=idx;
       DELETE FROM llm_bpe WHERE i=successor;
     END LOOP;
     SET piece_ids=(SELECT GROUP_CONCAT(UNHEX(LPAD(HEX(v.token_id),6,'0')) ORDER BY i SEPARATOR '')
         FROM llm_bpe a JOIN gg_vocab v ON v.piece=a.sym);
     IF piece_ids IS NULL OR LENGTH(piece_ids)<>3*(SELECT COUNT(*) FROM llm_bpe) THEN
       SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Incomplete model tokenization';
     END IF;
   END IF;
   SET ids=CONCAT(ids,piece_ids);
   IF LENGTH(ids)>3*limit_n THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='model context exceeded'; END IF;
 END WHILE;
 DROP TEMPORARY TABLE llm_bpe;
 RETURN ids;
END$$
CREATE OR REPLACE FUNCTION llm_piece(t INT) RETURNS BLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE s TEXT CHARSET utf8mb4;
 SET s=(SELECT CONVERT(piece USING utf8mb4) FROM gg_vocab WHERE token_id=t);
 RETURN (SELECT GROUP_CONCAT(CHAR(b) ORDER BY seq SEPARATOR '') FROM seq_1_to_256
   JOIN llm_octet ON glyph=BINARY SUBSTRING(s,seq,1) WHERE seq<=CHAR_LENGTH(s));
END$$
DELIMITER ;
