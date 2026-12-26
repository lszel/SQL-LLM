-- This executor implements one compiled Qwen schedule. Check both numbered
-- input slots before using cached states or dispatching any work.
DELIMITER $$
CREATE OR REPLACE PROCEDURE llm_check_schedule()
SQL SECURITY INVOKER
BEGIN
 IF EXISTS(SELECT 1 FROM gg_delay) OR EXISTS (
   SELECT 1 FROM gg_op o LEFT JOIN gg_tensor t ON t.id=o.weight_id
   LEFT JOIN gg_tensor bi ON bi.id=o.bias_id
   WHERE NOT (t.tensor_name <=> CASE o.id
     WHEN 0 THEN 'token_embd.weight' WHEN 505 THEN 'output_norm.weight' WHEN 506 THEN
       IF(EXISTS(SELECT 1 FROM gg_tensor WHERE tensor_name='output.weight'),'output.weight','token_embd.weight')
     ELSE CONCAT('blk.',(o.id-1) DIV 18,'.',
       ELT(1+MOD(o.id-1,18),'attn_norm','attn_q','attn_k','attn_v',NULL,NULL,NULL,NULL,NULL,
           'attn_output',NULL,'ffn_norm','ffn_gate',NULL,'ffn_up',NULL,'ffn_down',NULL),'.weight') END)
   OR NOT (bi.tensor_name <=> IF(o.id BETWEEN 1 AND 504 AND MOD(o.id-1,18) IN (1,2,3),
       REPLACE(t.tensor_name,'.weight','.bias'),NULL))
 ) THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Custom graph requires dynamic execution'; END IF;
 -- Offsets 1..18 repeat in each block. ELT gives the distance back
 -- to input 1. Input 2 is checked separately, including both residuals.
 IF (SELECT COUNT(*) FROM gg_op)<>507 OR (SELECT COUNT(*) FROM gg_link)<>646
 OR EXISTS (
   SELECT 1 FROM gg_schedule
   WHERE id NOT BETWEEN 0 AND 506 OR
    NOT (a <=> CASE WHEN id=0 THEN NULL WHEN id>=505 THEN id-1 ELSE
      id-ELT(1+MOD(id-1,18),1,1,2,3,3,3,2,1,1,1,11,1,1,1,3,2,1,7) END)
    OR NOT (b <=> CASE WHEN id BETWEEN 1 AND 504 THEN
      CASE MOD(id-1,18)+1 WHEN 7 THEN id-1 WHEN 9 THEN id-5
        WHEN 11 THEN id-1 WHEN 16 THEN id-1 WHEN 18 THEN id-1 END END)
    OR width_n<>CASE WHEN id=506 THEN 151936 WHEN id IN (0,505) THEN 1536
      ELSE ELT(1+MOD(id-1,18),1536,1536,256,256,1536,256,12,12,1536,1536,
               1536,1536,8960,8960,8960,8960,1536,1536) END
    OR op<>CASE WHEN id=0 THEN 'embedding' WHEN id=505 THEN 'rms' WHEN id=506 THEN 'linear'
      ELSE ELT(1+MOD(id-1,18),'rms','linear','linear','linear','rope','rope',
        'attention_scores','softmax','attention_values','linear','add','rms',
        'linear','silu','linear','mul','linear','add') END
 ) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Qwen graph differs from supported dependency schedule';
 END IF;
END$$
DELIMITER ;
-- Fixed Qwen2 rotary frequencies for 32768 shared context positions.
CREATE TABLE IF NOT EXISTS llm_rotation (
 pos_n SMALLINT UNSIGNED, slot_n TINYINT UNSIGNED,
 c DOUBLE NOT NULL, s DOUBLE NOT NULL, PRIMARY KEY(pos_n,slot_n)
) ENGINE=InnoDB;
REPLACE INTO llm_rotation
 SELECT p.seq,i.seq,COS(p.seq*POW(1000000,-i.seq/64e0)),SIN(p.seq*POW(1000000,-i.seq/64e0))
 FROM seq_0_to_32767 p CROSS JOIN seq_0_to_63 i;
-- Keep VEC_TOTEXT rounding on scalar reads. Pack each result before sorting
-- so GROUP_CONCAT stores fixed-width binary FP32 values in coordinate order.
-- LIMIT in llm_combine materializes the two operands before applying SiLU.
CREATE TABLE IF NOT EXISTS llm_kv(stage INT,p INT,h INT,key_v VARBINARY(512),mag DOUBLE,value_v VARBINARY(512),sid BIGINT DEFAULT (connection_id()),PRIMARY KEY(sid,stage,h,p)) ENGINE=InnoDB;
-- Vectors use native little-endian FP32. Recover dot products from
-- cosine distances and precomputed row norms. The residual stream is x.
DELIMITER $$
CREATE OR REPLACE FUNCTION llm_norm(op_id INT, x BLOB)
RETURNS BLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE n DOUBLE DEFAULT SQRT(POW(VEC_DISTANCE_EUCLIDEAN(x,REPEAT(0x00,LENGTH(x))),2)/1536+1e-6);
 DECLARE tid INT DEFAULT (SELECT weight_id FROM gg_op WHERE id=op_id);
 RETURN (SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
   (TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(x,1+4*s.i,4)),2))+0e0)*s.x/n,']')) ORDER BY s.i SEPARATOR '')
  FROM llm_small s WHERE s.tensor=tid);
END$$
CREATE OR REPLACE FUNCTION llm_project(tid INT,bid INT,x BLOB)
RETURNS BLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE n DOUBLE DEFAULT VEC_DISTANCE_EUCLIDEAN(x,REPEAT(0x00,LENGTH(x)));
 IF bid IS NULL THEN
  RETURN (SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
   IF(m.mag*n=0,0,(1-VEC_DISTANCE_COSINE(m.w,x))*m.mag*n),']')) ORDER BY r SEPARATOR '')
   FROM llm_mat m WHERE m.tensor=tid);
 END IF;
 RETURN (SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
   IF(m.mag*n=0,0,(1-VEC_DISTANCE_COSINE(m.w,x))*m.mag*n)+s.x,']')) ORDER BY r SEPARATOR '')
   FROM llm_mat m JOIN llm_small s ON s.tensor=bid AND s.i=m.r WHERE m.tensor=tid);
END$$
CREATE OR REPLACE FUNCTION llm_mv(op_id INT, x BLOB)
RETURNS BLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE tid,bid INT;
 SELECT weight_id,bias_id INTO tid,bid FROM gg_op WHERE id=op_id;
 RETURN llm_project(tid,bid,x);
END$$
CREATE OR REPLACE FUNCTION llm_combine(v1 BLOB,v2 BLOB,gated BOOLEAN)
RETURNS BLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 RETURN (SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
 IF(gated, a*b/(1+EXP(GREATEST(-500,LEAST(500,-a)))),a+b),']')) ORDER BY i SEPARATOR '')
 FROM (SELECT seq i,
 TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(v1,1+4*seq,4)),2))+0e0 a,
 TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(v2,1+4*seq,4)),2))+0e0 b
 FROM seq_0_to_8959 WHERE seq<LENGTH(v1) DIV 4 LIMIT 8960) d);
END$$
DELIMITER ;
DELIMITER $$
-- GGUF Qwen2 uses NeoX split-half rotations, 128 coordinates per head.
CREATE OR REPLACE FUNCTION llm_rope(v BLOB,position_n INT)
RETURNS BLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 IF position_n=0 THEN RETURN v; END IF;
 RETURN (SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
   (TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(v,1+256*seq+4*slot_n,4)),2))+0e0)*c+
   IF(seq MOD 2=0,-1,1)*(TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(v,1+256*(seq ^ 1)+4*slot_n,4)),2))+0e0)*s
  ,']')) ORDER BY seq,slot_n SEPARATOR '')
 FROM llm_rotation CROSS JOIN seq_0_to_23 WHERE pos_n=position_n AND seq<LENGTH(v) DIV 256);
END$$

CREATE OR REPLACE FUNCTION llm_put_kv(base_n INT,pos_n INT,k BLOB,v BLOB)
RETURNS BLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 INSERT INTO llm_kv(stage,p,h,key_v,mag,value_v) SELECT base_n,pos_n,seq,SUBSTR(k,1+512*seq,512),
    VEC_DISTANCE_EUCLIDEAN(SUBSTR(k,1+512*seq,512),REPEAT(0x00,512)),
    SUBSTR(v,1+512*seq,512) FROM seq_0_to_1;
 RETURN v;
END$$
CREATE OR REPLACE FUNCTION llm_store_kv(base_n INT, pos_n INT, x BLOB)
RETURNS BLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 RETURN llm_put_kv(base_n,pos_n,llm_rope(llm_mv(base_n+3,x),pos_n),llm_mv(base_n+4,x));
END$$

-- A query can run once every earlier K and V in this block is available.
-- Later positions in the same chunk are hidden by the causal filter.
CREATE OR REPLACE FUNCTION llm_heads(base_n INT,pos_n INT,q BLOB,owner_n BIGINT)
RETURNS BLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE v BLOB;
 IF pos_n=0 THEN
   SELECT GROUP_CONCAT(REPEAT(value_v,6) ORDER BY h SEPARATOR '') INTO v
     FROM llm_kv WHERE sid=owner_n AND stage=base_n AND p=0;
   RETURN v;
 END IF;
 RETURN (
 WITH scores AS (
   SELECT seq AS head_n,t.p,t.h,
    IFNULL(1-VEC_DISTANCE_COSINE(t.key_v,SUBSTR(q,seq*512+1,512)),0)
    *t.mag*VEC_DISTANCE_EUCLIDEAN(SUBSTR(q,seq*512+1,512),REPEAT(0x00,512))/SQRT(128) AS z
   FROM seq_0_to_11 STRAIGHT_JOIN llm_kv t ON t.sid=owner_n AND t.stage=base_n AND t.h=seq DIV 6 AND t.p<=pos_n
 ), stable AS (
   -- A partition-wide window MAX scales poorly at 32768 positions.
   SELECT head_n,p,h,EXP(z-peak) AS e FROM scores
   JOIN (SELECT head_n,MAX(z) AS peak FROM scores GROUP BY head_n) maxima USING(head_n)
 ), weights AS (
   SELECT h,p,MAX(IF(head_n MOD 6=0,e,NULL)) e0,
      MAX(IF(head_n MOD 6=1,e,NULL)) e1,
      MAX(IF(head_n MOD 6=2,e,NULL)) e2,
      MAX(IF(head_n MOD 6=3,e,NULL)) e3,
      MAX(IF(head_n MOD 6=4,e,NULL)) e4,
      MAX(IF(head_n MOD 6=5,e,NULL)) e5
   FROM stable GROUP BY h,p
 ), vals AS (
   SELECT SQL_SMALL_RESULT w.h,d.i,SUM(d.val*w.e0)/SUM(w.e0) v0,
      SUM(d.val*w.e1)/SUM(w.e1) v1,
      SUM(d.val*w.e2)/SUM(w.e2) v2,
      SUM(d.val*w.e3)/SUM(w.e3) v3,
      SUM(d.val*w.e4)/SUM(w.e4) v4,
      SUM(d.val*w.e5)/SUM(w.e5) v5
   FROM weights w STRAIGHT_JOIN llm_kv t ON t.sid=owner_n AND t.stage=base_n AND t.h=w.h AND t.p=w.p
   JOIN JSON_TABLE(VEC_TOTEXT(t.value_v),'$[*]' COLUMNS(i FOR ORDINALITY,val DOUBLE PATH '$')) d
   GROUP BY w.h,d.i
 ), heads AS (
   SELECT h,CONCAT(
     GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',v0,']')) ORDER BY i SEPARATOR ''),
     GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',v1,']')) ORDER BY i SEPARATOR ''),
     GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',v2,']')) ORDER BY i SEPARATOR ''),
     GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',v3,']')) ORDER BY i SEPARATOR ''),
     GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',v4,']')) ORDER BY i SEPARATOR ''),
     GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',v5,']')) ORDER BY i SEPARATOR '')) head_v FROM vals GROUP BY h
 )
 SELECT GROUP_CONCAT(head_v ORDER BY h SEPARATOR '') FROM heads);
END$$

DELIMITER ;
-- Up to four consecutive vectors share one scan of an unbiased projection.
DELIMITER $$
CREATE OR REPLACE FUNCTION gg_matrix_rows(tid INT,bid INT, inputs MEDIUMBLOB, width_n INT, lo INT, hi INT)
RETURNS MEDIUMBLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE cnt INT DEFAULT LENGTH(inputs) DIV width_n;
 DECLARE x0,x1,x2,x3,y0,y1,y2,y3 BLOB;
 DECLARE n0,n1,n2,n3 DOUBLE;
 SET x0=SUBSTR(inputs,1+0*width_n,width_n),
  n0=IF(cnt>0,VEC_DISTANCE_EUCLIDEAN(x0,REPEAT(0x00,width_n)),0),
  x1=SUBSTR(inputs,1+1*width_n,width_n),
  n1=IF(cnt>1,VEC_DISTANCE_EUCLIDEAN(x1,REPEAT(0x00,width_n)),0),
  x2=SUBSTR(inputs,1+2*width_n,width_n),
  n2=IF(cnt>2,VEC_DISTANCE_EUCLIDEAN(x2,REPEAT(0x00,width_n)),0),
  x3=SUBSTR(inputs,1+3*width_n,width_n),
  n3=IF(cnt>3,VEC_DISTANCE_EUCLIDEAN(x3,REPEAT(0x00,width_n)),0);
 IF bid IS NULL THEN
 SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
    IF(cnt<=0,NULL,IF(m.mag*n0=0,0,(1-VEC_DISTANCE_COSINE(m.w,x0))*m.mag*n0)),']')) ORDER BY r SEPARATOR ''),
  GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
    IF(cnt<=1,NULL,IF(m.mag*n1=0,0,(1-VEC_DISTANCE_COSINE(m.w,x1))*m.mag*n1)),']')) ORDER BY r SEPARATOR ''),
  GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
    IF(cnt<=2,NULL,IF(m.mag*n2=0,0,(1-VEC_DISTANCE_COSINE(m.w,x2))*m.mag*n2)),']')) ORDER BY r SEPARATOR ''),
  GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
    IF(cnt<=3,NULL,IF(m.mag*n3=0,0,(1-VEC_DISTANCE_COSINE(m.w,x3))*m.mag*n3)),']')) ORDER BY r SEPARATOR '')
 INTO y0,y1,y2,y3 FROM llm_mat m WHERE m.tensor=tid AND m.r>=lo AND m.r<hi;
 ELSE
 SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
    IF(cnt<=0,NULL,IF(m.mag*n0=0,0,(1-VEC_DISTANCE_COSINE(m.w,x0))*m.mag*n0)+bias.x),']')) ORDER BY r SEPARATOR ''),
  GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
    IF(cnt<=1,NULL,IF(m.mag*n1=0,0,(1-VEC_DISTANCE_COSINE(m.w,x1))*m.mag*n1)+bias.x),']')) ORDER BY r SEPARATOR ''),
  GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
    IF(cnt<=2,NULL,IF(m.mag*n2=0,0,(1-VEC_DISTANCE_COSINE(m.w,x2))*m.mag*n2)+bias.x),']')) ORDER BY r SEPARATOR ''),
  GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
    IF(cnt<=3,NULL,IF(m.mag*n3=0,0,(1-VEC_DISTANCE_COSINE(m.w,x3))*m.mag*n3)+bias.x),']')) ORDER BY r SEPARATOR '')
 INTO y0,y1,y2,y3 FROM llm_mat m JOIN llm_small bias ON bias.tensor=bid AND bias.i=m.r WHERE m.tensor=tid AND m.r>=lo AND m.r<hi;
 END IF;
 RETURN CONCAT(y0,IF(cnt>1,y1,''),IF(cnt>2,y2,''),IF(cnt>3,y3,''));
END$$
CREATE OR REPLACE FUNCTION llm_rows(op_id INT, inputs MEDIUMBLOB, width_n INT, lo INT, hi INT)
RETURNS MEDIUMBLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE tid INT DEFAULT (SELECT weight_id FROM gg_op WHERE id=op_id AND bias_id IS NULL);
 IF LENGTH(inputs)=width_n AND lo=0 AND hi>=8960 THEN RETURN llm_mv(op_id,inputs); END IF;
 RETURN gg_matrix_rows(tid,NULL,inputs,width_n,lo,hi);
END$$
DELIMITER ;
CREATE TABLE IF NOT EXISTS llm_work (
 job BIGINT UNSIGNED PRIMARY KEY, base_n INT, lanes INT, inputs MEDIUMBLOB NOT NULL
) ENGINE=InnoDB;
-- Upgrade the previous single-vector mailbox on an idle installation.
DELIMITER !!
BEGIN NOT ATOMIC
 IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema=DATABASE()
    AND table_name='llm_work' AND column_name='inputs' AND data_type='blob') THEN
   ALTER TABLE llm_work MODIFY inputs MEDIUMBLOB NOT NULL;
 END IF;
END!!
DELIMITER ;
CREATE TABLE IF NOT EXISTS llm_parts (
 lane INT, job BIGINT UNSIGNED, outputs MEDIUMBLOB NOT NULL, PRIMARY KEY(lane,job)
) ENGINE=InnoDB;
DELIMITER $$
-- Each helper holds its mark until the coordinator opens this stage.
-- The two release locks belong to the caller until the job is retired.
CREATE OR REPLACE FUNCTION llm_sync(job_n BIGINT UNSIGNED,phase_n INT,k INT,n INT)
RETURNS BOOLEAN NOT DETERMINISTIC NO SQL SQL SECURITY INVOKER
BEGIN
 DECLARE tag VARCHAR(54) DEFAULT CONCAT('gguf.sync.',job_n,'.',phase_n,'.');
 DECLARE mark_n VARCHAR(64) DEFAULT CONCAT(tag,k);
 DECLARE until_t DATETIME(6) DEFAULT SYSDATE(6)+INTERVAL 200000 MICROSECOND;
 DECLARE j INT DEFAULT 1;
 DECLARE ok BOOLEAN DEFAULT TRUE;
 DECLARE EXIT HANDLER FOR SQLEXCEPTION
 BEGIN
   IF k>0 THEN DO RELEASE_LOCK(mark_n); END IF;
   RESIGNAL;
 END;
 IF k=0 THEN
   WHILE j<n DO
     WHILE IS_USED_LOCK(CONCAT(tag,j)) IS NULL DO
       IF SYSDATE(6)>=until_t THEN RETURN FALSE; END IF;
       DO SLEEP(0.00025);
     END WHILE;
     SET j=j+1;
   END WHILE;
   RETURN GET_LOCK(mark_n,0)=1;
 END IF;
 IF GET_LOCK(mark_n,0)<>1 THEN RETURN FALSE; END IF;
 awaiting: WHILE IS_USED_LOCK(CONCAT(tag,0)) IS NULL DO
   IF SYSDATE(6)>=until_t OR IS_USED_LOCK(CONCAT('gguf.job.',job_n)) IS NULL THEN
     SET ok=FALSE;
     LEAVE awaiting;
   END IF;
   DO SLEEP(0.00025);
 END WHILE;
 DO RELEASE_LOCK(mark_n);
 RETURN ok;
END$$

-- Single-token decode. Keep the two projections and SiLU on the same
-- connection. No lane enters SiLU or multiply before all predecessors finish.
CREATE OR REPLACE FUNCTION llm_staged(b INT,x BLOB,k INT,n INT,job_n BIGINT UNSIGNED)
RETURNS BLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE lo INT DEFAULT k*8960 DIV n;
 DECLARE hi INT DEFAULT (k+1)*8960 DIV n;
 DECLARE g,u BLOB;
 DECLARE activated MEDIUMTEXT;
 SET g=llm_rows(b+13,x,6144,lo,hi);
 SET u=llm_rows(b+15,x,6144,lo,hi);
 IF n=1 THEN RETURN llm_gated(g,u); END IF;
 IF NOT llm_sync(job_n,1,k,n) THEN RETURN ''; END IF;
 SELECT CONCAT('[',GROUP_CONCAT(a/(1+EXP(GREATEST(-500,LEAST(500,-a)))) ORDER BY i),']')
   INTO activated FROM (
     SELECT seq i,TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(g,1+4*seq,4)),2))+0e0 a
     FROM seq_0_to_8959 WHERE seq<hi-lo LIMIT 8960) coordinates;
 IF NOT llm_sync(job_n,2,k,n) THEN RETURN ''; END IF;
 RETURN (SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
   val*(TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(u,4*i-3,4)),2))+0e0)
  ,']')) ORDER BY i SEPARATOR '')
   FROM JSON_TABLE(activated,'$[*]' COLUMNS(i FOR ORDINALITY,val DOUBLE PATH '$')) d);
END$$
-- Task numbers are gg_op IDs. For paired projections the first ID
-- names a group whose members have the same predecessor. For elementwise
-- multiplication (16), context_n is the synchronization job ID. For causal
-- attention (7) it is the connection ID owning the visible KV rows.
CREATE OR REPLACE FUNCTION llm_slice(task_n INT,v MEDIUMBLOB,k INT,n INT,context_n BIGINT UNSIGNED)
RETURNS MEDIUMBLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE kind_n INT DEFAULT 1+MOD(task_n-1,18);
 DECLARE lo,hi,tid,winner INT;
 -- Task 0 is a graph wave of sibling projections. The first byte is
 -- the count, then six bytes per operator (weight, bias+1, output width).
 -- Generic matrix packet: position count, tensor, optional bias, rows, vectors.
 IF task_n=-1 THEN
   SET tid=CONV(HEX(SUBSTR(v,2,4)),16,10),lo=CONV(HEX(SUBSTR(v,6,4)),16,10),
       hi=CONV(HEX(SUBSTR(v,10,2)),16,10);
   RETURN gg_matrix_rows(tid,NULLIF(lo,0)-1,SUBSTR(v,12),(LENGTH(v)-11) DIV ASCII(v),
                         k*hi DIV n,(k+1)*hi DIV n);
 END IF;
 IF task_n=0 THEN
   SET tid=CONV(HEX(SUBSTR(v,2+6*k,2)),16,10),lo=CONV(HEX(SUBSTR(v,4+6*k,2)),16,10);
   RETURN llm_project(tid,NULLIF(lo,0)-1,SUBSTR(v,2+6*ASCII(v)));
 END IF;
 IF kind_n=16 THEN
   RETURN llm_staged(task_n-16,v,k,n,context_n);
 ELSEIF task_n=506 THEN
   SET tid=(SELECT weight_id FROM gg_op WHERE id=506);
   SELECT r INTO winner FROM llm_mat
    WHERE tensor=tid AND r>=k*151936 DIV n AND r<(k+1)*151936 DIV n
    ORDER BY IF(mag=0,0,(1-VEC_DISTANCE_COSINE(w,v))*mag) DESC,r LIMIT 1;
   RETURN UNHEX(LPAD(HEX(winner),6,'0'));
 ELSEIF kind_n=2 THEN
   SET v=SUBSTR(v,6144*k+1,6144);
   RETURN CONCAT(llm_mv(task_n,v),llm_mv(task_n+1,v),llm_mv(task_n+2,v));
 ELSEIF kind_n=7 THEN
   RETURN llm_heads(task_n-7,CONV(HEX(SUBSTR(v,6146*k+1,2)),16,10),
     SUBSTR(v,6146*k+3,6144),context_n);
 ELSEIF kind_n=14 THEN
   RETURN llm_gated(SUBSTR(v,35840*k+1,35840),SUBSTR(v,LENGTH(v) DIV 2+35840*k+1,35840));
 ELSEIF kind_n=13 THEN
   -- All gate rows followed by all up rows, split on a matrix boundary.
   IF n=1 THEN RETURN CONCAT(llm_rows(task_n,v,6144,0,8960),llm_rows(task_n+2,v,6144,0,8960)); END IF;
   SET lo=(k MOD (n DIV 2))*17920 DIV n,hi=((k MOD (n DIV 2))+1)*17920 DIV n;
   RETURN llm_rows(task_n+IF(k<n DIV 2,0,2),v,6144,lo,hi);
 ELSEIF kind_n IN (10,17) THEN
   IF n=1 AND LENGTH(v)=IF(kind_n=17,35840,6144) THEN RETURN llm_mv(task_n,v); END IF;
   RETURN llm_rows(task_n,v,IF(kind_n=17,35840,6144),k*1536 DIV n,(k+1)*1536 DIV n);
 END IF;
 SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unknown parallel projection';
END$$
CREATE OR REPLACE PROCEDURE llm_lane(k INT,seconds_n INT)
SQL SECURITY INVOKER
BEGIN
 DECLARE id_n BIGINT UNSIGNED;
 DECLARE b,n,worked INT DEFAULT 0;
 DECLARE v,answer_v MEDIUMBLOB;
 DECLARE owner_n BIGINT;
 DECLARE ready VARCHAR(64);
 DECLARE tag VARCHAR(64) DEFAULT CONCAT('gguf.lane.',k);
 DECLARE started DATETIME DEFAULT SYSDATE();
 DECLARE EXIT HANDLER FOR SQLEXCEPTION
 BEGIN
   IF ready IS NOT NULL THEN DO RELEASE_LOCK(ready); END IF;
   DO RELEASE_LOCK(tag);
   RESIGNAL;
 END;
 IF k IS NULL OR k NOT BETWEEN 1 AND 127 OR @@in_transaction OR NOT @@autocommit OR COALESCE(GET_LOCK(tag,0),0)<>1 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Requires an idle connection and a free lane 1..127';
 END IF;
 DELETE FROM llm_parts WHERE lane=k;
 polling: WHILE TIMESTAMPDIFF(SECOND,started,SYSDATE())<seconds_n DO
   IF IS_USED_LOCK('gguf.stop') IS NOT NULL THEN LEAVE polling; END IF;
   IF IS_USED_LOCK('gguf.slot') IS NULL OR IS_USED_LOCK(CONCAT('gguf.enable.',k)) IS NULL THEN
     DO SLEEP(IF(IS_USED_LOCK('gguf.slot') IS NULL,0.0015,0.002));
     ITERATE polling;
   END IF;
   SET id_n=NULL;
   -- Only the input mailbox needs to see the in-flight SELECT.
   SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
   SELECT job,base_n,lanes,inputs INTO id_n,b,n,v FROM llm_work WHERE lanes>k ORDER BY job DESC LIMIT 1;
   IF id_n IS NULL THEN
     DO SLEEP(0.0004);
   ELSE
     IF b<>506 AND MOD(b-1,18)=6 THEN
       -- Read only this job's already published KV rows. The caller cannot
       -- commit them inside SELECT llm(). Never use this isolation for weights.
       SET owner_n=IS_USED_LOCK(CONCAT('gguf.job.',id_n));
       IF owner_n IS NULL THEN ITERATE polling; END IF;
       SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
       SELECT llm_slice(b,v,k,n,owner_n) INTO answer_v;
       IF NOT (IS_USED_LOCK(CONCAT('gguf.job.',id_n)) <=> owner_n) THEN ITERATE polling; END IF;
     ELSE
       SET answer_v=llm_slice(b,v,k,n,id_n);
     END IF;
     INSERT INTO llm_parts VALUES(k,id_n,answer_v);
     SET ready=CONCAT('gguf.ready.',id_n,'.',k);
     DO GET_LOCK(ready,0);
     SET worked=worked+1;
     WHILE IS_USED_LOCK(CONCAT('gguf.job.',id_n)) IS NOT NULL DO
       DO SLEEP(0.0004);
     END WHILE;
     DO RELEASE_LOCK(ready);
     SET ready=NULL;
   END IF;
 END WHILE;
 DO RELEASE_LOCK(tag);
 SELECT k AS lane,worked AS slices;
END$$

CREATE OR REPLACE PROCEDURE llm_worker(seconds_n INT)
SQL SECURITY INVOKER
BEGIN
 CALL llm_lane(1,seconds_n);
END$$

CREATE OR REPLACE FUNCTION llm_local(task_n INT,v MEDIUMBLOB)
RETURNS MEDIUMBLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE kind_n INT DEFAULT 1+MOD(task_n-1,18);
 DECLARE j INT DEFAULT 0;
 DECLARE res MEDIUMBLOB DEFAULT '';
 IF task_n=0 THEN
   WHILE j<ASCII(v) DO
     SET res=CONCAT(res,llm_slice(0,v,j,1,NULL)),j=j+1;
   END WHILE;
   RETURN res;
 END IF;
 IF task_n<>506 AND kind_n IN (2,7,14) THEN
   WHILE j<LENGTH(v) DIV CASE kind_n WHEN 2 THEN 6144 WHEN 7 THEN 6146 ELSE 71680 END DO
     SET res=CONCAT(res,llm_slice(task_n,v,j,1,CONNECTION_ID())),j=j+1;
   END WHILE;
   RETURN res;
 END IF;
 RETURN llm_slice(task_n,v,0,1,CONNECTION_ID());
END$$
CREATE OR REPLACE PROCEDURE llm_release_job(job_n BIGINT UNSIGNED,lanes_n INT,staged BOOLEAN)
SQL SECURITY INVOKER
BEGIN
 DECLARE phase_n INT DEFAULT 1;
 DECLARE tag VARCHAR(64);
 WHILE staged AND phase_n<=2 DO
   SET tag=CONCAT('gguf.sync.',job_n,'.',phase_n,'.0');
   IF IS_USED_LOCK(tag)=CONNECTION_ID() THEN DO RELEASE_LOCK(tag); END IF;
   SET phase_n=phase_n+1;
 END WHILE;
 DO RELEASE_LOCK(CONCAT('gguf.job.',job_n));
 WHILE lanes_n>1 DO
   SET lanes_n=lanes_n-1;
   DO RELEASE_LOCK(CONCAT('gguf.enable.',lanes_n));
 END WHILE;
 DO RELEASE_LOCK('gguf.slot');
END$$
CREATE OR REPLACE FUNCTION llm_dispatch(b INT,v MEDIUMBLOB)
RETURNS MEDIUMBLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE id_n BIGINT UNSIGNED;
 DECLARE n INT DEFAULT COALESCE(@llm_threads,16);
 DECLARE kind_n INT DEFAULT 1+MOD(b-1,18);
 DECLARE failed BOOLEAN DEFAULT FALSE;
 DECLARE first_half MEDIUMBLOB DEFAULT '';
 DECLARE k,bytes_n,spins INT DEFAULT 0;
 DECLARE part_v,y0,y1,y2,y3 MEDIUMBLOB DEFAULT '';
 DECLARE ready VARCHAR(64);
 DECLARE EXIT HANDLER FOR SQLEXCEPTION
 BEGIN
   IF id_n IS NOT NULL THEN
     CALL llm_release_job(id_n,n,kind_n=16);
   END IF;
   RESIGNAL;
 END;
 IF n NOT IN (1,2,4,8,16,32,36,64,128) THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected 1,2,4,8,16,32,36,64,128 threads'; END IF;
 IF n=1 OR NOT COALESCE(@llm_parallel,1) THEN RETURN llm_local(b,v); END IF;
 IF b=-1 THEN
   -- Avoid waking more lanes than the row range or work can support.
   SET bytes_n=CONV(HEX(SUBSTR(v,10,2)),16,10);
   SET n=LEAST(n,bytes_n,GREATEST(1,bytes_n*(LENGTH(v)-11) DIV 4194304));
   IF n<2 THEN RETURN llm_local(b,v); END IF;
 END IF;
 IF b=0 THEN
   IF ASCII(v)>n OR ASCII(v)<2 THEN RETURN llm_local(b,v); END IF;
   SET n=ASCII(v);
 END IF;
 -- In prefill each lane owns a complete token. Decode uses task 16.
 IF b<>506 AND kind_n IN (2,7,14) THEN
   SET k=LENGTH(v) DIV CASE kind_n WHEN 2 THEN 6144 WHEN 7 THEN 6146 ELSE 71680 END;
   IF k=1 OR k>n THEN RETURN llm_local(b,v); END IF;
   SET n=k;
 END IF;
 IF b<>506 AND kind_n=10 AND LENGTH(v)<18432 THEN RETURN llm_local(b,v); END IF;
 IF b<>506 AND kind_n IN (10,17) THEN SET n=LEAST(n,4); END IF;
 SET k=1;
 WHILE k<n DO
   IF IS_USED_LOCK(CONCAT('gguf.lane.',k)) IS NULL THEN RETURN llm_local(b,v); END IF;
   SET k=k+1;
 END WHILE;
 IF GET_LOCK('gguf.slot',0)<>1 THEN RETURN llm_local(b,v); END IF;
 SET id_n=UUID_SHORT();
 DO GET_LOCK(CONCAT('gguf.job.',id_n),0);
 INSERT INTO llm_work VALUES(id_n,b,n,v);
 SET k=1;
 WHILE k<n DO DO GET_LOCK(CONCAT('gguf.enable.',k),0); SET k=k+1; END WHILE;
 SET k=0;
 gather: WHILE k<n DO
   IF k=0 THEN
     SET part_v=llm_slice(b,v,0,n,IF(kind_n=16,id_n,CONNECTION_ID()));
   ELSE
     SET ready=CONCAT('gguf.ready.',id_n,'.',k),part_v=NULL;
     WHILE IS_USED_LOCK(ready) IS NULL AND spins<375 DO
       DO SLEEP(0.0004);
       SET spins=spins+1;
     END WHILE;
     IF IS_USED_LOCK(ready) IS NOT NULL THEN
       SET STATEMENT innodb_snapshot_isolation=OFF FOR SELECT outputs INTO part_v FROM llm_parts WHERE lane=k AND job=id_n FOR UPDATE;
       SET STATEMENT innodb_snapshot_isolation=OFF FOR DELETE FROM llm_parts WHERE lane=k AND job=id_n;
     END IF;
     IF part_v IS NULL THEN
       IF kind_n=16 THEN
         SET part_v='';
       ELSE
         SET part_v=llm_slice(b,v,k,n,CONNECTION_ID());
         SET @llm_fallbacks=COALESCE(@llm_fallbacks,0)+1;
       END IF;
     ELSEIF LENGTH(part_v)>0 THEN
       SET @llm_slices=COALESCE(@llm_slices,0)+1;
     END IF;
   END IF;
   IF kind_n=16 AND LENGTH(part_v)=0 THEN
     SET failed=TRUE,k=k+1;
     ITERATE gather;
   END IF;
   IF b=-1 THEN
     SET bytes_n=CONV(HEX(SUBSTR(v,10,2)),16,10);
     SET bytes_n=4*(((k+1)*bytes_n DIV n)-(k*bytes_n DIV n));
   ELSEIF b=0 THEN
     SET bytes_n=4*CONV(HEX(SUBSTR(v,6+6*k,2)),16,10);
   ELSEIF b=506 THEN
     SET bytes_n=3;
   ELSEIF kind_n=2 THEN
     SET bytes_n=8192;
   ELSEIF kind_n=7 THEN
     SET bytes_n=6144;
   ELSEIF kind_n=14 THEN
     SET bytes_n=35840;
   ELSEIF kind_n=16 THEN
     SET bytes_n=4*(((k+1)*8960 DIV n)-(k*8960 DIV n));
   ELSEIF kind_n=13 THEN
     IF k=n DIV 2 THEN
       SET first_half=CONCAT(y0,y1,y2,y3),y0='',y1='',y2='',y3='';
     END IF;
     SET bytes_n=4*(((k+1)*17920 DIV n)-(k*17920 DIV n));
   ELSE
     SET bytes_n=4*(((k+1)*1536 DIV n)-(k*1536 DIV n));
   END IF;
   IF part_v IS NULL OR LENGTH(part_v)<>bytes_n*CASE
       WHEN b=-1 THEN ASCII(v) WHEN b IN (0,506) OR kind_n IN (2,7,14) THEN 1 WHEN kind_n=17 THEN LENGTH(v) DIV 35840 ELSE LENGTH(v) DIV 6144 END THEN
     SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Incomplete parallel projection';
   END IF;
   SET y0=CONCAT(y0,LEFT(part_v,bytes_n)),y1=CONCAT(y1,SUBSTR(part_v,1+bytes_n,bytes_n)),
       y2=CONCAT(y2,SUBSTR(part_v,1+2*bytes_n,bytes_n)),y3=CONCAT(y3,SUBSTR(part_v,1+3*bytes_n,bytes_n));
   SET k=k+1;
 END WHILE;
 DELETE FROM llm_work WHERE job=id_n;
 CALL llm_release_job(id_n,n,kind_n=16);
 IF failed THEN
   -- A missed barrier invalidates the whole node, not just one slice.
   SET @llm_fallbacks=COALESCE(@llm_fallbacks,0)+1;
   RETURN llm_local(b,v);
 END IF;
 RETURN CONCAT(first_half,y0,y1,y2,y3);
END$$
-- Barrier between full gate/up projections and activation. LIMIT forces
-- materialization of the 8960 double-precision SiLU values before multiply.
CREATE OR REPLACE FUNCTION llm_gated(g BLOB,u BLOB)
RETURNS BLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 RETURN (SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
   activated.val*(TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(u,1+4*i,4)),2))+0e0)
  ,']')) ORDER BY i SEPARATOR '')
 FROM (SELECT i,a/(1+EXP(GREATEST(-500,LEAST(500,-a)))) AS val
   FROM (SELECT seq i,TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(g,1+4*seq,4)),2))+0e0 a
         FROM seq_0_to_8959 LIMIT 8960) coordinates LIMIT 8960) activated);
END$$

CREATE OR REPLACE FUNCTION llm_ff(b INT,v BLOB)
RETURNS MEDIUMBLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE paired MEDIUMBLOB;
 IF LENGTH(v)=6144 THEN RETURN llm_dispatch(b+16,v); END IF;
 SET paired=llm_dispatch(b+13,v);
 RETURN llm_dispatch(b+14,paired);
END$$

-- Rerank all local maxima with the same expression and tie break.
CREATE OR REPLACE FUNCTION llm_winner(x BLOB)
RETURNS INT MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE candidates BLOB DEFAULT llm_dispatch(506,x);
 DECLARE tid INT DEFAULT (SELECT weight_id FROM gg_op WHERE id=506);
 RETURN (SELECT m.r FROM seq_0_to_127 STRAIGHT_JOIN llm_mat m
   ON m.tensor=tid AND m.r=CAST(CONV(HEX(SUBSTR(candidates,1+3*seq,3)),16,10) AS UNSIGNED)
   WHERE 3*seq<LENGTH(candidates)
   ORDER BY IF(m.mag=0,0,(1-VEC_DISTANCE_COSINE(m.w,x))*m.mag) DESC,m.r LIMIT 1);
END$$

DELIMITER ;
DELIMITER $$
CREATE OR REPLACE FUNCTION llm_attention(base_n INT,pos_n INT,x BLOB)
RETURNS BLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE projections,q,v BLOB;
 SET projections=llm_dispatch(base_n+2,x);
 SET v=llm_put_kv(base_n,pos_n,llm_rope(SUBSTR(projections,6145,1024),pos_n),RIGHT(projections,1024));
 SET q=llm_rope(LEFT(projections,6144),pos_n);
 RETURN llm_heads(base_n,pos_n,q,CONNECTION_ID());
END$$
CREATE OR REPLACE FUNCTION llm_step(token_n INT, pos_n INT, nblocks INT)
RETURNS BLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE x,a BLOB;
 DECLARE base_n INT DEFAULT 0;
 SET x=(SELECT w FROM llm_mat WHERE tensor=(SELECT weight_id FROM gg_op WHERE id=0) AND r=token_n);
 WHILE base_n<nblocks*18 DO
   SET a=llm_attention(base_n,pos_n,llm_norm(base_n+1,x));
   SET x=llm_combine(x,llm_dispatch(base_n+10,a),FALSE);
   SET a=llm_norm(base_n+12,x);
   SET x=llm_combine(x,llm_dispatch(base_n+17,llm_ff(base_n,a)),FALSE);
   IF x IS NULL OR LENGTH(x)<>6144 THEN
     SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Missing or invalid Qwen projection';
   END IF;
   SET base_n=base_n+18;
 END WHILE;
 RETURN x;
END$$
DELIMITER ;

-- Move a chunk through each block in causal order. Only the current
-- and earlier positions have KV rows when attention reads them.
DELIMITER $$
CREATE OR REPLACE FUNCTION llm_block_span(ids MEDIUMBLOB, start_n INT, cnt INT, first_b INT, stop_b INT, initial_v BLOB)
RETURNS BLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE j,t,b INT DEFAULT 0;
 DECLARE states,att,proj,norms,qkv,queries BLOB DEFAULT '';
 DECLARE hidden_v MEDIUMBLOB;
 DECLARE x BLOB;
 SET b=first_b;
 IF first_b=0 THEN
 WHILE j<cnt DO
   SET t=CONV(HEX(SUBSTR(ids,1+3*(start_n+j),3)),16,10);
   SET states=CONCAT(states,(SELECT w FROM llm_mat WHERE tensor=(SELECT weight_id FROM gg_op WHERE id=0) AND r=t)),j=j+1;
 END WHILE;
 ELSE
   SET states=initial_v;
 END IF;
 WHILE b<stop_b DO
   SET att='',norms='',queries='',j=0;
   WHILE j<cnt DO
     SET norms=CONCAT(norms,llm_norm(b+1,SUBSTR(states,1+j*6144,6144))),j=j+1;
   END WHILE;
   IF b<>486 THEN SET qkv=llm_dispatch(b+2,norms); END IF;
   SET j=0;
   WHILE j<cnt DO
     SET x=SUBSTR(norms,1+j*6144,6144);
     -- Earlier positions have no consumers after the last KV write.
     IF b=486 AND start_n+j+1<LENGTH(ids) DIV 3 THEN
       SET x=llm_store_kv(b,start_n+j,x);
     ELSEIF b=486 THEN
       SET att=llm_attention(b,start_n+j,x);
     ELSE
       SET proj=SUBSTR(qkv,1+j*8192,8192);
       SET x=llm_put_kv(b,start_n+j,llm_rope(SUBSTR(proj,6145,1024),start_n+j),RIGHT(proj,1024));
       SET queries=CONCAT(queries,UNHEX(LPAD(HEX(start_n+j),4,'0')),llm_rope(LEFT(proj,6144),start_n+j));
     END IF;
     SET j=j+1;
   END WHILE;
   IF b=486 THEN
     IF LENGTH(att)=0 THEN RETURN NULL; END IF;
     SET states=RIGHT(states,6144),cnt=1;
   ELSE
     SET att=llm_dispatch(b+7,queries);
   END IF;
   SET proj=llm_dispatch(b+10,att),norms='',j=0;
   WHILE j<cnt DO
     SET x=llm_combine(SUBSTR(states,1+j*6144,6144),SUBSTR(proj,1+j*6144,6144),FALSE);
     SET states=INSERT(states,1+j*6144,6144,x);
     SET norms=CONCAT(norms,llm_norm(b+12,x)),j=j+1;
   END WHILE;
   SET hidden_v=llm_ff(b,norms);
   SET proj=llm_dispatch(b+17,hidden_v),j=0;
   WHILE j<cnt DO
     SET x=llm_combine(SUBSTR(states,1+j*6144,6144),SUBSTR(proj,1+j*6144,6144),FALSE);
     IF x IS NULL OR LENGTH(x)<>6144 THEN
       SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid batch projection';
     END IF;
     SET states=INSERT(states,1+j*6144,6144,x),j=j+1;
   END WHILE;
   SET b=b+18;
 END WHILE;
 RETURN states;
END$$
CREATE OR REPLACE FUNCTION llm_prefill(ids MEDIUMBLOB,start_n INT,cnt INT)
RETURNS BLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 RETURN RIGHT(llm_block_span(ids,start_n,cnt,0,504,NULL),6144);
END$$

-- The Text2SQL demo uses a small buffer pool. Finish a block for the
-- full prompt before moving on, retaining only the previous block vectors.
CREATE OR REPLACE FUNCTION llm_prefill_prompt(ids MEDIUMBLOB,start_n INT,batch_n INT)
RETURNS BLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE b,j,n INT DEFAULT 0;
 DECLARE states,next_v MEDIUMBLOB;
 DECLARE chunk_v BLOB;
 DECLARE total_n INT DEFAULT LENGTH(ids) DIV 3-start_n;
 IF total_n NOT BETWEEN 1 AND 256 OR batch_n NOT BETWEEN 1 AND 4 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Bad prompt window';
 END IF;
 WHILE b<504 DO
   SET j=0,next_v='';
   WHILE j<total_n DO
     SET n=LEAST(batch_n,total_n-j);
     SET chunk_v=llm_block_span(ids,start_n+j,n,b,b+18,SUBSTR(states,1+6144*j,6144*n));
     IF b<486 THEN
       SET next_v=CONCAT(next_v,chunk_v);
     END IF;
     SET j=j+n;
   END WHILE;
   SET states=next_v,b=b+18;
 END WHILE;
 RETURN chunk_v;
END$$
DELIMITER ;
DELIMITER $$
CREATE OR REPLACE FUNCTION llm_budget(input_n INT, requested INT)
RETURNS INT DETERMINISTIC NO SQL
BEGIN
 IF requested IS NULL OR requested NOT BETWEEN 1 AND 8192 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected 1..8192 output tokens';
 END IF;
 IF input_n IS NULL OR input_n NOT BETWEEN 1 AND 32767 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected 1..32767 input tokens including chat framing';
 END IF;
 RETURN LEAST(requested,32768-input_n);
END$$
DELIMITER ;
