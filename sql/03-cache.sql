-- MariaDB 11.8. Persistent projection cache for the immutable Qwen GGUF.
CREATE TABLE IF NOT EXISTS llm_mat (
  tensor INT NOT NULL, r INT NOT NULL, w BLOB NOT NULL, mag DOUBLE NOT NULL,
  PRIMARY KEY(tensor,r)
) ENGINE=InnoDB ROW_FORMAT=DYNAMIC;

CREATE TABLE IF NOT EXISTS llm_scales (
  code BINARY(2) PRIMARY KEY, lut BINARY(128) NOT NULL
) ENGINE=InnoDB;

DELIMITER $$
CREATE OR REPLACE PROCEDURE llm_scales_init()
BEGIN
  CREATE TEMPORARY TABLE halves (code BINARY(2) PRIMARY KEY, val DOUBLE NOT NULL);
  INSERT INTO halves SELECT CHAR(seq MOD 256,seq DIV 256),
    gg_half(CHAR(seq MOD 256,seq DIV 256)) FROM seq_0_to_65535 WHERE seq DIV 1024 MOD 32<>31;
  INSERT IGNORE INTO llm_scales SELECT code,
    VEC_FROMTEXT(CONCAT('[',GROUP_CONCAT(val*(CAST(seq AS SIGNED)-16) ORDER BY seq),']'))
    FROM halves CROSS JOIN seq_0_to_31 GROUP BY code;
  DROP TEMPORARY TABLE halves;
END$$
DELIMITER ;
DELIMITER $$
CREATE OR REPLACE PROCEDURE llm_pack_output(IN tid INT,IN first_r INT,IN bpr INT,IN nr INT)
BEGIN
  CREATE TEMPORARY TABLE IF NOT EXISTS q6_scale(i INT PRIMARY KEY,d DOUBLE) ENGINE=InnoDB;
  DELETE FROM q6_scale;
  INSERT INTO q6_scale SELECT i,gg_half(RIGHT(b,2)) FROM cache_blocks;
  REPLACE INTO llm_mat(tensor,r,w,mag)
  SELECT tid,first_r+j,vec,VEC_DISTANCE_EUCLIDEAN(vec,REPEAT(0x00,1024*bpr))
  FROM (SELECT i DIV bpr j,GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',CONCAT_WS(',',
    multiplier*((((ASCII(SUBSTR(lo,1,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,1,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,2,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,2,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,3,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,3,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,4,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,4,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,5,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,5,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,6,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,6,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,7,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,7,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,8,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,8,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,9,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,9,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,10,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,10,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,11,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,11,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,12,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,12,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,13,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,13,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,14,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,14,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,15,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,15,1))>>hs)&3)+0e0)-32),
    multiplier*((((ASCII(SUBSTR(lo,16,1))>>ls)&15)+16*((ASCII(SUBSTR(hi,16,1))>>hs)&3)+0e0)-32)
    ),']')) ORDER BY i,seq SEPARATOR '') vec
  FROM (
    SELECT i,seq,SUBSTR(b,1+64*(seq DIV 8)+16*(seq MOD 4),16) lo,
      SUBSTR(b,129+32*(seq DIV 8)+16*(seq MOD 2),16) hi,
      4*(seq DIV 4 MOD 2) ls,2*(seq DIV 2 MOD 4) hs,
      d*(CAST((ASCII(SUBSTR(b,193+seq,1))+128) MOD 256 AS SIGNED)-128) multiplier
    FROM cache_blocks JOIN q6_scale USING(i) CROSS JOIN seq_0_to_15
  ) groups16 GROUP BY i DIV bpr) q;
END$$
DELIMITER ;
DELIMITER $$
-- All finite half values map exactly to FP32. Keep signed zero and
-- subnormals. Nonfinite entries are rejected before indexing the LUT.
CREATE OR REPLACE FUNCTION gg_float_lut(kt INT)
RETURNS MEDIUMBLOB DETERMINISTIC READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE lut MEDIUMBLOB;
 SELECT GROUP_CONCAT(CASE
   WHEN kt=30 THEN CONCAT(0x0000,CHAR(seq MOD 256,seq DIV 256))
   WHEN (seq & 31744)=31744 THEN 0x00000000
   WHEN seq=32768 THEN 0x00000080
   WHEN (seq & 31744)=0 THEN VEC_FROMTEXT(CONCAT('[',gg_half(CHAR(seq MOD 256,seq DIV 256)),']'))
   ELSE REVERSE(UNHEX(LPAD(HEX(((seq & 32768)<<16)+((seq & 32767)<<13)+939524096),8,'0')))
 END ORDER BY seq SEPARATOR '') INTO lut FROM seq_0_to_65535;
 IF NOT (LENGTH(lut)<=>262144) THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Incomplete float conversion table'; END IF;
 RETURN lut;
END$$
CREATE OR REPLACE PROCEDURE llm_prepare(IN tid INT, IN lo INT, IN until_row INT)
BEGIN
  DECLARE p BIGINT;
  DECLARE first_r,nx,ny,bpr,nr,kt,bs INT;
  DECLARE buf,lut16 MEDIUMBLOB;
  DECLARE exp_mask INT;
  SELECT pos,cols,rows_n,kind,block_bytes,cols DIV block_n INTO p,nx,ny,kt,bs,bpr FROM gg_tensor WHERE id=tid;
  IF kt NOT IN(0,1,6,8,14,30) OR kt IS NULL OR lo<0 OR until_row>ny OR lo>=until_row OR nx NOT BETWEEN 1 AND 16383 OR bpr IS NULL OR bpr<1 OR nx<>bpr*CASE kt WHEN 0 THEN 1 WHEN 1 THEN 1 WHEN 30 THEN 1 WHEN 6 THEN 32 WHEN 8 THEN 32 ELSE 256 END OR bs<>CASE kt WHEN 0 THEN 4 WHEN 1 THEN 2 WHEN 30 THEN 2 WHEN 6 THEN 22 WHEN 8 THEN 34 ELSE 210 END THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Bad projection'; END IF;
  CREATE TEMPORARY TABLE IF NOT EXISTS cache_blocks (i INT PRIMARY KEY,b VARBINARY(210)) ENGINE=InnoDB;
  IF kt IN (1,30) THEN
    CREATE TEMPORARY TABLE IF NOT EXISTS gg_float_tables(kind INT PRIMARY KEY,data_b MEDIUMBLOB) ENGINE=InnoDB;
    IF NOT EXISTS(SELECT 1 FROM gg_float_tables WHERE kind=kt) THEN
      INSERT INTO gg_float_tables VALUES(kt,gg_float_lut(kt));
    END IF;
    SET lut16=(SELECT data_b FROM gg_float_tables WHERE kind=kt),exp_mask=IF(kt=1,31744,32640);
  END IF;
  SET first_r=lo;
  WHILE first_r<until_row DO
    SET nr=LEAST(IF(kt=14,LEAST(512,65536 DIV bpr),65536 DIV bpr),until_row-first_r);
    IF (SELECT COUNT(*) FROM llm_mat WHERE tensor=tid AND r BETWEEN first_r AND first_r+nr-1)<>nr THEN
      SET buf=gg_bytes(p+first_r*bpr*bs,nr*bpr*bs);
      IF kt IN (1,30) THEN
        REPLACE INTO llm_mat(tensor,r,w,mag)
        SELECT tid,first_r+j,vec,VEC_DISTANCE_EUCLIDEAN(vec,REPEAT(0x00,4*nx))
        FROM (SELECT i DIV nx j,
            GROUP_CONCAT(SUBSTR(lut16,1+code_n*4,4) ORDER BY i SEPARATOR '') vec
            FROM (SELECT seq i,ASCII(SUBSTR(buf,1+2*seq,1))+256*ASCII(SUBSTR(buf,2+2*seq,1)) code_n
                  FROM seq_0_to_65535 WHERE seq<nr*nx) codes
            GROUP BY i DIV nx HAVING MAX((code_n & exp_mask)=exp_mask)=0) packed_rows;
        -- REPLACE counts overwritten rows twice on a resumed import.
        -- The common width/count check below also catches nonfinite rows.
      ELSEIF kt=0 THEN
        REPLACE INTO llm_mat(tensor,r,w,mag)
        SELECT tid,first_r+seq,SUBSTR(buf,1+seq*nx*4,nx*4),
          VEC_DISTANCE_EUCLIDEAN(SUBSTR(buf,1+seq*nx*4,nx*4),REPEAT(0x00,4*nx))
        FROM seq_0_to_65535 WHERE seq<nr;
      ELSE
      DELETE FROM cache_blocks;
      INSERT INTO cache_blocks SELECT seq,SUBSTRING(buf,seq*bs+1,bs) FROM seq_0_to_65535 WHERE seq<nr*bpr;
      IF kt=6 THEN
        REPLACE INTO llm_mat(tensor,r,w,mag)
        SELECT tid,first_r+j,vec,VEC_DISTANCE_EUCLIDEAN(vec,REPEAT(0x00,4*nx))
        FROM (SELECT i DIV bpr j,GROUP_CONCAT(CONCAT(
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,7,1))>>0)&15)+16*((ASCII(SUBSTR(b,3,1))>>0)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,8,1))>>0)&15)+16*((ASCII(SUBSTR(b,3,1))>>1)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,9,1))>>0)&15)+16*((ASCII(SUBSTR(b,3,1))>>2)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,10,1))>>0)&15)+16*((ASCII(SUBSTR(b,3,1))>>3)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,11,1))>>0)&15)+16*((ASCII(SUBSTR(b,3,1))>>4)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,12,1))>>0)&15)+16*((ASCII(SUBSTR(b,3,1))>>5)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,13,1))>>0)&15)+16*((ASCII(SUBSTR(b,3,1))>>6)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,14,1))>>0)&15)+16*((ASCII(SUBSTR(b,3,1))>>7)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,15,1))>>0)&15)+16*((ASCII(SUBSTR(b,4,1))>>0)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,16,1))>>0)&15)+16*((ASCII(SUBSTR(b,4,1))>>1)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,17,1))>>0)&15)+16*((ASCII(SUBSTR(b,4,1))>>2)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,18,1))>>0)&15)+16*((ASCII(SUBSTR(b,4,1))>>3)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,19,1))>>0)&15)+16*((ASCII(SUBSTR(b,4,1))>>4)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,20,1))>>0)&15)+16*((ASCII(SUBSTR(b,4,1))>>5)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,21,1))>>0)&15)+16*((ASCII(SUBSTR(b,4,1))>>6)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,22,1))>>0)&15)+16*((ASCII(SUBSTR(b,4,1))>>7)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,7,1))>>4)&15)+16*((ASCII(SUBSTR(b,5,1))>>0)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,8,1))>>4)&15)+16*((ASCII(SUBSTR(b,5,1))>>1)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,9,1))>>4)&15)+16*((ASCII(SUBSTR(b,5,1))>>2)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,10,1))>>4)&15)+16*((ASCII(SUBSTR(b,5,1))>>3)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,11,1))>>4)&15)+16*((ASCII(SUBSTR(b,5,1))>>4)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,12,1))>>4)&15)+16*((ASCII(SUBSTR(b,5,1))>>5)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,13,1))>>4)&15)+16*((ASCII(SUBSTR(b,5,1))>>6)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,14,1))>>4)&15)+16*((ASCII(SUBSTR(b,5,1))>>7)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,15,1))>>4)&15)+16*((ASCII(SUBSTR(b,6,1))>>0)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,16,1))>>4)&15)+16*((ASCII(SUBSTR(b,6,1))>>1)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,17,1))>>4)&15)+16*((ASCII(SUBSTR(b,6,1))>>2)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,18,1))>>4)&15)+16*((ASCII(SUBSTR(b,6,1))>>3)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,19,1))>>4)&15)+16*((ASCII(SUBSTR(b,6,1))>>4)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,20,1))>>4)&15)+16*((ASCII(SUBSTR(b,6,1))>>5)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,21,1))>>4)&15)+16*((ASCII(SUBSTR(b,6,1))>>6)&1)),4),
          SUBSTR(lut,1+4*(((ASCII(SUBSTR(b,22,1))>>4)&15)+16*((ASCII(SUBSTR(b,6,1))>>7)&1)),4)
        ) ORDER BY i SEPARATOR '') vec
        FROM cache_blocks STRAIGHT_JOIN llm_scales FORCE INDEX (PRIMARY) ON code=LEFT(b,2) GROUP BY i DIV bpr) q;
      ELSEIF kt=8 THEN
        CREATE TEMPORARY TABLE IF NOT EXISTS q8_lut(code BINARY(2) PRIMARY KEY,lut VARBINARY(1024)) ENGINE=InnoDB;
        INSERT INTO q8_lut
        SELECT k.code,VEC_FROMTEXT(CONCAT('[',GROUP_CONCAT(gg_half(k.code)*IF(seq<128,seq,CAST(seq AS SIGNED)-256)
          ORDER BY seq),']'))
        FROM (SELECT DISTINCT LEFT(b,2) code FROM cache_blocks) k
        LEFT JOIN q8_lut old ON old.code=k.code CROSS JOIN seq_0_to_255
        WHERE old.code IS NULL GROUP BY k.code;
        REPLACE INTO llm_mat(tensor,r,w,mag)
        SELECT tid,first_r+j,vec,VEC_DISTANCE_EUCLIDEAN(vec,REPEAT(0x00,4*nx))
        FROM (SELECT i DIV bpr j,GROUP_CONCAT(CONCAT(
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,3,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,4,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,5,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,6,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,7,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,8,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,9,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,10,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,11,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,12,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,13,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,14,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,15,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,16,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,17,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,18,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,19,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,20,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,21,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,22,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,23,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,24,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,25,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,26,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,27,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,28,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,29,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,30,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,31,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,32,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,33,1)),4),
          SUBSTR(lut,1+4*ASCII(SUBSTR(b,34,1)),4)
        ) ORDER BY i SEPARATOR '') vec
        FROM cache_blocks STRAIGHT_JOIN q8_lut ON code=LEFT(b,2) GROUP BY i DIV bpr) q;
      ELSE
        CALL llm_pack_output(tid,first_r,bpr,nr);
      END IF;
      END IF;
      IF (SELECT COUNT(*) FROM llm_mat WHERE tensor=tid AND r BETWEEN first_r AND first_r+nr-1 AND LENGTH(w)=4*nx)<>nr THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Projection cache incomplete';
      END IF;
    END IF;
    SET first_r=first_r+nr;
  END WHILE;
  DROP TEMPORARY TABLE cache_blocks;
END$$
DELIMITER ;
DELIMITER $$
CREATE OR REPLACE PROCEDURE llm_prepare_partition(IN worker INT, IN workers INT)
BEGIN
  DECLARE i,n,k INT;
  DECLARE done BOOLEAN DEFAULT FALSE;
  DECLARE matrices CURSOR FOR SELECT DISTINCT t.id,t.rows_n,t.kind FROM gg_tensor t
    JOIN gg_op o ON o.weight_id=t.id WHERE o.op IN ('embedding','linear')
    AND (t.kind=14 OR MOD(t.id,workers)=worker);
  DECLARE CONTINUE HANDLER FOR NOT FOUND SET done=TRUE;
  IF workers IS NULL OR worker IS NULL OR workers<1 OR worker<0 OR worker>=workers THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid projection partition';
  END IF;
  OPEN matrices;
  scan_matrices: LOOP
    FETCH matrices INTO i,n,k;
    IF done THEN LEAVE scan_matrices; END IF;
    IF k=14 THEN
      IF n*worker DIV workers<n*(worker+1) DIV workers THEN
        CALL llm_prepare(i,n*worker DIV workers,n*(worker+1) DIV workers);
      END IF;
    ELSE
      CALL llm_prepare(i,0,n);
    END IF;
  END LOOP;
  CLOSE matrices;
END$$
DELIMITER ;
CREATE TABLE IF NOT EXISTS llm_small (tensor INT,i INT,x DOUBLE NOT NULL, PRIMARY KEY(tensor,i)) ENGINE=InnoDB;
DELIMITER $$
CREATE OR REPLACE PROCEDURE llm_small_init()
BEGIN
 DECLARE t,kt,bs INT;
 DECLARE raw_b BLOB;
 DECLARE done BOOLEAN DEFAULT FALSE;
 DECLARE vectors CURSOR FOR SELECT id,kind,block_bytes FROM gg_tensor WHERE kind IN (0,1,30) AND rows_n=1 AND cols BETWEEN 1 AND 16383;
 DECLARE CONTINUE HANDLER FOR NOT FOUND SET done=TRUE;
 OPEN vectors;
 scan_vectors: LOOP
   FETCH vectors INTO t,kt,bs;
   IF done THEN LEAVE scan_vectors; END IF;
   SET raw_b=(SELECT gg_bytes(pos,nbytes) FROM gg_tensor WHERE id=t);
   REPLACE INTO llm_small SELECT t,seq,gg_decode(SUBSTR(raw_b,bs*seq+1,bs),kt,0)
     FROM seq_0_to_16382 WHERE seq<LENGTH(raw_b) DIV bs;
 END LOOP;
 CLOSE vectors;
END$$
DELIMITER ;
DELIMITER $$
CREATE OR REPLACE PROCEDURE llm_verify_cache()
BEGIN
 IF
    EXISTS(SELECT 1 FROM gg_tensor t LEFT JOIN
      (SELECT tensor,COUNT(*) AS nr,MIN(r) AS lo,MAX(r) AS hi,MIN(LENGTH(w)) AS width_min,MAX(LENGTH(w)) AS width_max FROM llm_mat GROUP BY tensor) m
      ON t.id=m.tensor WHERE EXISTS(SELECT 1 FROM gg_op o WHERE o.weight_id=t.id AND o.op IN ('linear','embedding')) AND
      (m.nr IS NULL OR m.nr<>t.rows_n OR m.lo<>0 OR m.hi<>t.rows_n-1 OR m.width_min<>4*t.cols OR m.width_max<>4*t.cols)) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Incomplete graph vector cache';
 END IF;
END$$
DELIMITER ;
