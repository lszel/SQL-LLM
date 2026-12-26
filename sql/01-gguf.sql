CREATE OR REPLACE FUNCTION gg_read_part(n INT) RETURNS LONGBLOB
NOT DETERMINISTIC READS SQL DATA SQL SECURITY DEFINER
RETURN IF(n BETWEEN 0 AND 9999,LOAD_FILE(CONCAT('/models/',LPAD(n,4,'0'),'.bin')),NULL);
-- Fixed local directory and bounded reads. Do not grant the application FILE.
DELIMITER $$
CREATE OR REPLACE FUNCTION gg_float32_le(bytes4 VARBINARY(4))
RETURNS DOUBLE DETERMINISTIC NO SQL
BEGIN
  DECLARE bits_n BIGINT DEFAULT CONV(HEX(REVERSE(bytes4)),16,10);
  DECLARE exponent_n INT DEFAULT (bits_n DIV 8388608) MOD 256;
  IF exponent_n=255 OR OCTET_LENGTH(bytes4)<>4 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid float32';
  END IF;
  RETURN IF(bits_n>=2147483648,-1,1) *
    ((bits_n MOD 8388608)+IF(exponent_n=0,0,8388608))*POW(2,GREATEST(1,exponent_n)-150);
END$$
DELIMITER ;
-- GGUF v3 little-endian. Byte offsets in this module are zero-based.
CREATE TABLE IF NOT EXISTS gg_model (
 id INT PRIMARY KEY, digest CHAR(64) NOT NULL, size_bytes BIGINT NOT NULL,
 architecture VARCHAR(64), tensor_count INT, data_start BIGINT,
 status ENUM('loading','indexed','ready') NOT NULL DEFAULT 'loading'
) ENGINE=InnoDB;
CREATE TABLE IF NOT EXISTS gg_chunk (
 part INT PRIMARY KEY, payload LONGBLOB NOT NULL, digest CHAR(64) NOT NULL
) ENGINE=InnoDB;
CREATE TABLE IF NOT EXISTS gg_meta (
 k VARCHAR(200) PRIMARY KEY, kind INT, item_kind INT, items BIGINT,
 pos BIGINT, nbytes BIGINT, txt VARCHAR(512)
) ENGINE=InnoDB;
CREATE TABLE IF NOT EXISTS gg_tensor (
 id INT PRIMARY KEY, tensor_name VARCHAR(200) UNIQUE, cols INT, rows_n INT, kind INT,
 pos BIGINT UNIQUE, nbytes BIGINT, block_n INT, block_bytes INT
) ENGINE=InnoDB;

DELIMITER $$
CREATE OR REPLACE FUNCTION gg_uint(b VARBINARY(8)) RETURNS BIGINT UNSIGNED
DETERMINISTIC NO SQL RETURN CONV(HEX(REVERSE(b)),16,10)$$

CREATE OR REPLACE PROCEDURE gg_index()
BEGIN
 DECLARE h LONGBLOB;
 DECLARE p,sz,nt,nk,cnt,span_n,off_n,base_n BIGINT DEFAULT 0;
 DECLARE i,j,typ,item,dim_n,nx,ny,bn,bs,alignment_n INT DEFAULT 0;
 DECLARE nm VARCHAR(200);
 DECLARE v VARCHAR(512);
 SELECT payload INTO h FROM gg_chunk WHERE part=0;
 IF h IS NULL OR LEFT(h,8)<>0x4747554603000000 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected little-endian GGUF v3';
 END IF;
 SET nt=gg_uint(SUBSTR(h,9,8)),nk=gg_uint(SUBSTR(h,17,8)),p=24,alignment_n=32;
 IF nt NOT BETWEEN 1 AND 10000 OR nk NOT BETWEEN 1 AND 10000 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid directory counts';
 END IF;
 WHILE i<nk DO
   SET sz=gg_uint(SUBSTR(h,p+1,8)),p=p+8;
   SET nm=SUBSTR(h,p+1,sz),p=p+sz,typ=gg_uint(SUBSTR(h,p+1,4)),p=p+4;
   SET item=typ,cnt=1,v=NULL;
   IF typ=9 THEN
     SET item=gg_uint(SUBSTR(h,p+1,4)),cnt=gg_uint(SUBSTR(h,p+5,8)),p=p+12;
   END IF;
   SET off_n=p;
   IF item=8 THEN
     SET j=0;
     WHILE j<cnt DO
       SET sz=gg_uint(SUBSTR(h,p+1,8)),p=p+8;
       IF typ=8 THEN SET v=LEFT(SUBSTR(h,p+1,sz),512); END IF;
       SET p=p+sz,j=j+1;
       IF p>OCTET_LENGTH(h) THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Metadata exceeds header chunk'; END IF;
     END WHILE;
   ELSE
     SET span_n=CASE WHEN item IN (0,1,7) THEN 1 WHEN item IN (2,3) THEN 2
       WHEN item IN (4,5,6) THEN 4 WHEN item IN (10,11,12) THEN 8 ELSE 0 END;
     IF span_n=0 THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unknown metadata type'; END IF;
     IF typ=6 THEN SET v=gg_float32_le(SUBSTR(h,p+1,4));
     ELSEIF typ<>9 THEN SET v=gg_uint(SUBSTR(h,p+1,span_n)); END IF;
     SET p=p+cnt*span_n;
   END IF;
   INSERT INTO gg_meta VALUES(nm,typ,item,cnt,off_n,p-off_n,v);
   IF nm='general.alignment' THEN SET alignment_n=v; END IF;
   SET i=i+1;
 END WHILE;
 SET i=0;
 WHILE i<nt DO
   SET sz=gg_uint(SUBSTR(h,p+1,8)),p=p+8,nm=SUBSTR(h,p+1,sz),p=p+sz;
   SET dim_n=gg_uint(SUBSTR(h,p+1,4)),p=p+4;
   IF dim_n NOT IN (1,2) THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected vector or matrix'; END IF;
   SET nx=gg_uint(SUBSTR(h,p+1,8)),p=p+8,ny=1;
   IF dim_n=2 THEN SET ny=gg_uint(SUBSTR(h,p+1,8)),p=p+8; END IF;
   SET typ=gg_uint(SUBSTR(h,p+1,4)),off_n=gg_uint(SUBSTR(h,p+5,8)),p=p+12;
   SET bn=CASE WHEN typ IN (0,1,30) THEN 1 WHEN typ IN (2,3,6,7,8) THEN 32 ELSE 256 END;
   SET bs=CASE typ WHEN 0 THEN 4 WHEN 1 THEN 2 WHEN 30 THEN 2 WHEN 2 THEN 18 WHEN 3 THEN 20
     WHEN 6 THEN 22 WHEN 7 THEN 24 WHEN 8 THEN 34 WHEN 12 THEN 144 WHEN 13 THEN 176 WHEN 14 THEN 210 ELSE 0 END;
   IF bs=0 OR nx MOD bn<>0 OR p>OCTET_LENGTH(h) OR off_n MOD alignment_n<>0 THEN
     SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unsupported GGML type or invalid tensor';
   END IF;
   INSERT INTO gg_tensor VALUES(i,nm,nx,ny,typ,off_n,(nx DIV bn)*ny*bs,bn,bs);
   SET i=i+1;
 END WHILE;
 SET base_n=((p+alignment_n-1) DIV alignment_n)*alignment_n;
 UPDATE gg_tensor SET pos=pos+base_n ORDER BY pos DESC;
 IF EXISTS(SELECT 1 FROM (SELECT pos+nbytes AS e,LEAD(pos) OVER(ORDER BY pos) AS nxt FROM gg_tensor) q
    WHERE e>COALESCE(nxt,(SELECT size_bytes FROM gg_model WHERE id=1))) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid tensor extent';
 END IF;
 UPDATE gg_model SET tensor_count=nt,data_start=base_n,architecture=(SELECT txt FROM gg_meta WHERE k='general.architecture'),status='indexed' WHERE id=1;
END$$
DELIMITER ;
