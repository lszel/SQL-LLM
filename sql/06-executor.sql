 CREATE TABLE IF NOT EXISTS gg_history(node_n INT,p INT,h INT,v BLOB,mag DOUBLE,sid BIGINT DEFAULT (CONNECTION_ID()),PRIMARY KEY(sid,node_n,h,p)) ENGINE=InnoDB;
 CREATE TABLE IF NOT EXISTS gg_score(node_n INT,head_n INT,p INT,z DOUBLE,sid BIGINT DEFAULT (CONNECTION_ID()),PRIMARY KEY(sid,node_n,head_n,p)) ENGINE=InnoDB;
 CREATE TABLE IF NOT EXISTS gg_prob LIKE gg_score;
ALTER TABLE gg_history MODIFY v BLOB;
CREATE TABLE IF NOT EXISTS gg_settings(
 singleton INT PRIMARY KEY CHECK(singleton=1),
 rope_dim INT NOT NULL CHECK(rope_dim BETWEEN 2 AND 16382 AND rope_dim MOD 2=0),
 theta DOUBLE NOT NULL CHECK(theta>0),epsilon DOUBLE NOT NULL CHECK(epsilon>0),
 context_n INT NOT NULL CHECK(context_n>0)
) ENGINE=InnoDB;
INSERT IGNORE INTO gg_settings VALUES(1,128,1000000,1e-6,32768);
-- Upgrade the original numbered DAG. Only the known ordering check is
-- removed. Dependency validity now belongs to gg_compile().
DELIMITER $$
BEGIN NOT ATOMIC
 IF EXISTS(SELECT 1 FROM information_schema.check_constraints
   WHERE constraint_schema=DATABASE() AND table_name='gg_link'
   AND constraint_name='CONSTRAINT_1' AND check_clause='`src` < `dst`') THEN
   ALTER TABLE gg_link DROP CONSTRAINT CONSTRAINT_1;
 END IF;
END$$
DELIMITER ;
-- A delayed input reads the source at t-1, initially a zero vector.
CREATE TABLE IF NOT EXISTS gg_delay (
 src INT NOT NULL REFERENCES gg_op(id), dst INT NOT NULL REFERENCES gg_op(id),
 input_no INT NOT NULL, PRIMARY KEY(dst,input_no), CHECK(input_no IN (1,2))
) ENGINE=InnoDB;

DELIMITER $$
CREATE OR REPLACE PROCEDURE gg_clear()
SQL SECURITY INVOKER
BEGIN
 DELETE FROM gg_history WHERE sid=CONNECTION_ID();
 DELETE FROM gg_score WHERE sid=CONNECTION_ID();
 DELETE FROM gg_prob WHERE sid=CONNECTION_ID();
END$$
CREATE OR REPLACE PROCEDURE gg_build(IN output_id INT,IN greedy BOOLEAN)
SQL SECURITY INVOKER
build_plan: BEGIN
 DECLARE level_n INT DEFAULT 0;
 DECLARE count_n INT;
 DECLARE requested INT DEFAULT output_id;
 SET @gg_plan_hit=0;
 CALL gg_clear();
 DROP TEMPORARY TABLE IF EXISTS gg_raw;
 CREATE TEMPORARY TABLE gg_raw ENGINE=InnoDB AS
 SELECT o.id,BINARY o.op op,o.width_n w,o.weight_id tid,o.bias_id bid,
   COALESCE(l.src,x.src) a,COALESCE(r.src,y.src) b,x.src IS NOT NULL da,y.src IS NOT NULL db,
   t.cols nx,t.rows_n ny,t.kind kt,u.cols bx,u.kind bk,u.rows_n by_n,
   c.rope_dim,c.theta,c.epsilon,c.context_n,
   EXISTS(SELECT 1 FROM gg_model WHERE architecture='llama') adjacent
 FROM gg_op o CROSS JOIN gg_settings c
 LEFT JOIN gg_tensor t ON t.id=o.weight_id LEFT JOIN gg_tensor u ON u.id=o.bias_id
 LEFT JOIN gg_link l ON l.dst=o.id AND l.input_no=1
 LEFT JOIN gg_link r ON r.dst=o.id AND r.input_no=2
 LEFT JOIN gg_delay x ON x.dst=o.id AND x.input_no=1
 LEFT JOIN gg_delay y ON y.dst=o.id AND y.input_no=2;
 IF EXISTS(SELECT 1 FROM gg_link e LEFT JOIN gg_op s ON s.id=e.src
   LEFT JOIN gg_op d ON d.id=e.dst LEFT JOIN gg_delay z USING(dst,input_no)
   WHERE e.input_no NOT IN (1,2) OR s.id IS NULL OR d.id IS NULL OR z.src IS NOT NULL)
   OR EXISTS(SELECT 1 FROM gg_delay e LEFT JOIN gg_op s ON s.id=e.src
      LEFT JOIN gg_op d ON d.id=e.dst WHERE s.id IS NULL OR d.id IS NULL) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Missing node or invalid/duplicate graph input';
 END IF;
 CREATE TEMPORARY TABLE IF NOT EXISTS gg_clock(t INT,target_id INT,token_mode BOOLEAN,limit_n INT) ENGINE=InnoDB;
 IF EXISTS(SELECT 1 FROM gg_clock WHERE target_id <=> requested AND token_mode=greedy) THEN
   IF NOT EXISTS(SELECT 1 FROM (SELECT * FROM gg_raw EXCEPT SELECT * FROM gg_saved) differences)
      AND NOT EXISTS(SELECT 1 FROM (SELECT * FROM gg_saved EXCEPT SELECT * FROM gg_raw) differences) THEN
     UPDATE gg_clock SET t=0;
     UPDATE gg_state s JOIN gg_plan p ON s.id=p.id
       SET s.val=IF(p.feedback,REPEAT(0x00,4*p.w),NULL),s.prev_v=NULL,s.activation_v=NULL;
     SET @gg_plan_hit=1;
     LEAVE build_plan;
   END IF;
 END IF;
 DELETE FROM gg_clock;
 DROP TEMPORARY TABLE IF EXISTS gg_keep,gg_tokens;
 DROP TEMPORARY TABLE IF EXISTS gg_plan,gg_state,gg_saved,gg_groups;
 CREATE TEMPORARY TABLE gg_saved ENGINE=InnoDB AS SELECT * FROM gg_raw;
 CREATE TEMPORARY TABLE gg_plan(
   id INT PRIMARY KEY, op VARCHAR(32), w INT, tid INT,bid INT,
   a INT,b INT,da BOOLEAN,db BOOLEAN,wave INT,terminal BOOLEAN DEFAULT FALSE,needed BOOLEAN DEFAULT TRUE,
   parent_op VARCHAR(32),dim_n INT,heads INT,kv INT,theta DOUBLE,eps DOUBLE,
   feedback BOOLEAN DEFAULT FALSE, winner BOOLEAN DEFAULT FALSE, end_n BIGINT, fused BOOLEAN DEFAULT FALSE, row_split BOOLEAN DEFAULT FALSE,
   INDEX(wave,a,id),INDEX(wave,id)
 ) ENGINE=InnoDB;
 INSERT INTO gg_plan(id,op,w,tid,bid,a,b,da,db,parent_op,dim_n,heads,kv,theta,eps,feedback,winner)
 SELECT p.id,p.op,p.w,p.tid,p.bid,p.a,p.b,p.da,p.db,a.op,
   CASE p.op WHEN 'attention_scores' THEN a.w DIV NULLIF(p.w,0)
             WHEN 'attention_values' THEN p.w DIV NULLIF(a.w,0) ELSE p.rope_dim END,
   IF(p.op='attention_values',a.w,p.w),
   CASE p.op WHEN 'attention_scores' THEN b.w DIV NULLIF(a.w DIV NULLIF(p.w,0),0)
             WHEN 'attention_values' THEN b.w DIV NULLIF(p.w DIV NULLIF(a.w,0),0) END,
   p.theta,p.epsilon,EXISTS(SELECT 1 FROM gg_delay WHERE src=p.id),greedy AND p.id=output_id
 FROM gg_raw p LEFT JOIN gg_raw a ON p.a=a.id LEFT JOIN gg_raw b ON p.b=b.id;
 IF NOT EXISTS(SELECT 1 FROM gg_plan) OR EXISTS(
   SELECT 1 FROM gg_plan p
   LEFT JOIN gg_plan a ON a.id=p.a LEFT JOIN gg_plan b ON b.id=p.b
   LEFT JOIN gg_tensor t ON t.id=p.tid LEFT JOIN gg_tensor bias ON bias.id=p.bid
   WHERE p.w<1 OR BINARY p.op NOT IN ('input','embedding','linear','rms','rope','add','mul',
     'identity','relu','sigmoid','silu','attention_scores','softmax','attention_values')
   OR (p.a IS NULL)<>(p.op IN ('input','embedding'))
   OR (p.b IS NOT NULL)<>(p.op IN ('add','mul','attention_scores','attention_values'))
   OR (p.op IN ('linear','rms','embedding'))<>(p.tid IS NOT NULL)
   OR (p.tid IS NOT NULL AND (t.cols IS NULL OR t.kind IS NULL OR t.rows_n IS NULL OR t.rows_n<1))
   OR (p.bid IS NOT NULL AND (p.op<>'linear' OR bias.cols IS NULL OR bias.kind IS NULL OR NOT (bias.rows_n <=> 1) OR bias.kind NOT IN (0,1,30) OR bias.cols<>p.w))
   OR (p.op='linear' AND (t.cols<>a.w OR t.rows_n<>p.w OR t.kind NOT IN (0,1,6,8,14,30)))
   OR (p.op='embedding' AND (t.cols<>p.w OR t.kind NOT IN (0,1,6,8,14,30)))
   OR (p.op='rms' AND (t.cols<>p.w OR t.kind NOT IN (0,1,30) OR t.rows_n<>1))
   OR (p.op='rope' AND p.w MOD p.dim_n<>0)
   OR (p.op IN ('add','mul','identity','relu','sigmoid','silu','rope','rms') AND p.w<>a.w)
   OR (p.op IN ('add','mul') AND p.w<>b.w)
   OR (p.op='attention_scores' AND (a.w MOD p.w<>0))
   OR (p.op='softmax' AND p.w<>a.w)
   OR (p.op='attention_values' AND (p.w MOD a.w<>0 OR a.op<>'softmax'))
   OR (a.op='attention_scores' AND (p.op<>'softmax' OR p.da))
   OR b.op='attention_scores'
   OR (p.op IN ('attention_scores','attention_values') AND
      (p.dim_n IS NULL OR p.dim_n<1 OR p.kv IS NULL OR p.kv<1 OR b.w<>p.kv*p.dim_n OR p.heads MOD p.kv<>0))
   OR (p.w>16383 AND NOT p.winner)
   OR (p.winner AND (p.op<>'linear' OR p.bid IS NOT NULL OR p.w>16777216))
 ) THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid graph operator, input count or tensor shape'; END IF;
 IF output_id IS NULL THEN
   SELECT COUNT(*),MIN(p.id) INTO count_n,output_id FROM gg_plan p
     WHERE NOT EXISTS(SELECT 1 FROM gg_link e WHERE e.src=p.id);
   IF count_n<>1 THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Select one graph output explicitly'; END IF;
 END IF;
 UPDATE gg_plan SET terminal=TRUE WHERE id=output_id;
 IF ROW_COUNT()<>1 OR EXISTS(SELECT 1 FROM gg_plan p
   LEFT JOIN gg_plan a ON p.a=a.id LEFT JOIN gg_plan b ON p.b=b.id
   LEFT JOIN gg_plan aa ON a.a=aa.id LEFT JOIN gg_plan ba ON b.a=ba.id
   WHERE a.winner OR b.winner
    OR (p.op='attention_values' AND (NOT (aa.op <=> 'attention_scores') OR aa.kv<>p.kv OR p.da))
    OR (a.op='softmax' AND aa.op='attention_scores' AND p.op<>'attention_values')
    OR (b.op='softmax' AND ba.op='attention_scores')
    OR (p.terminal AND (p.op='attention_scores' OR (p.op='softmax' AND a.op='attention_scores')))
 ) THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid graph output or attention chain'; END IF;
 -- Kahn waves. A node in this UPDATE cannot release another in the same wave.
 WHILE EXISTS(SELECT 1 FROM gg_plan WHERE wave IS NULL) DO
   UPDATE gg_plan p LEFT JOIN gg_plan a ON a.id=p.a LEFT JOIN gg_plan b ON b.id=p.b
   SET p.wave=level_n WHERE p.wave IS NULL
     AND (p.a IS NULL OR p.da OR a.wave<level_n)
     AND (p.b IS NULL OR p.db OR b.wave<level_n);
   IF ROW_COUNT()=0 THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Instantaneous cycle: use gg_delay for feedback'; END IF;
   SET level_n=level_n+1;
 END WHILE;
 -- Only execute ancestors of the requested result, including future
 -- feedback sources. Validate even disconnected components above.
 IF EXISTS(SELECT 1 FROM gg_plan p WHERE NOT terminal
    AND NOT EXISTS(SELECT 1 FROM gg_link e WHERE e.src=p.id)) THEN
   UPDATE gg_plan SET needed=terminal;
   REPEAT
     UPDATE gg_plan parent JOIN gg_plan child ON parent.id IN (child.a,child.b)
       SET parent.needed=TRUE WHERE child.needed AND NOT parent.needed;
   UNTIL ROW_COUNT()=0 END REPEAT;
   DELETE FROM gg_plan WHERE NOT needed;
 END IF;
 -- A private SiLU result can be evaluated inside its only consumer.
 UPDATE gg_plan p JOIN gg_plan m ON m.a=p.id
 LEFT JOIN gg_plan other_op ON other_op.b=p.id OR (other_op.a=p.id AND other_op.id<>m.id)
 SET p.fused=TRUE WHERE p.op='silu' AND NOT p.feedback AND NOT p.terminal
   AND m.op='mul' AND NOT m.da AND other_op.id IS NULL;
 -- Bind packet descriptors and scatter offsets once per graph.
 CREATE TEMPORARY TABLE gg_groups(
   wave INT,a INT,da BOOLEAN,cnt INT,total_n BIGINT,packet BLOB,PRIMARY KEY(wave,a,da)
 ) ENGINE=InnoDB;
 INSERT INTO gg_groups SELECT wave,a,da,COUNT(*),SUM(w),
   IF(COUNT(*)>128 OR MAX(tid NOT BETWEEN 0 AND 65535 OR COALESCE(bid NOT BETWEEN 0 AND 65534,FALSE)),NULL,
      GROUP_CONCAT(CONCAT(UNHEX(LPAD(HEX(tid),4,'0')),UNHEX(LPAD(HEX(COALESCE(bid+1,0)),4,'0')),
      UNHEX(LPAD(HEX(w),4,'0'))) ORDER BY id SEPARATOR ''))
 FROM gg_plan WHERE op='linear' AND NOT winner GROUP BY wave,a,da;
 UPDATE gg_plan p JOIN (SELECT id,MAX(w) OVER(PARTITION BY wave,a,da) max_rows,SUM(w) OVER(PARTITION BY wave,a,da ORDER BY id) stop_n
   FROM gg_plan WHERE op='linear' AND NOT winner) g USING(id) JOIN gg_raw src ON src.id=p.a
   SET p.end_n=g.stop_n,p.row_split=(g.max_rows*src.w>=2097152);
 CREATE TEMPORARY TABLE gg_state(id INT PRIMARY KEY,val MEDIUMBLOB,prev_v MEDIUMBLOB,activation_v MEDIUMBLOB) ENGINE=InnoDB;
 INSERT INTO gg_state(id,val) SELECT id,IF(feedback,REPEAT(0x00,4*w),NULL) FROM gg_plan;
 INSERT INTO gg_clock SELECT 0,requested,greedy,context_n FROM gg_saved LIMIT 1;
END$$
CREATE OR REPLACE PROCEDURE gg_compile(IN output_id INT)
SQL SECURITY INVOKER
BEGIN
 DECLARE vocab_id INT;
 SELECT IF(COUNT(*)=1,MIN(o.id),NULL) INTO vocab_id FROM gg_op o
 WHERE o.op='linear' AND o.width_n>16383 AND NOT EXISTS(SELECT 1 FROM gg_link WHERE src=o.id)
 AND EXISTS(SELECT 1 FROM gg_op e JOIN gg_tensor t ON t.id=e.weight_id WHERE e.op='embedding' AND t.rows_n=o.width_n);
 CALL gg_build(COALESCE(output_id,vocab_id),vocab_id IS NOT NULL AND COALESCE(output_id,vocab_id)=vocab_id);
END$$
DELIMITER ;
DELIMITER $$
-- One position's key or value per KV head. Nodes, not block numbers,
-- own the history. Query heads share contiguous groups of KV heads.
CREATE OR REPLACE PROCEDURE gg_remember(node_id INT,pos_n INT,x BLOB,bytes_n INT,kv_n INT)
SQL SECURITY INVOKER
BEGIN
 INSERT INTO gg_history(node_n,p,h,v,mag) SELECT node_id,pos_n,seq,SUBSTR(x,1+bytes_n*seq,bytes_n),
   VEC_DISTANCE_EUCLIDEAN(SUBSTR(x,1+bytes_n*seq,bytes_n),REPEAT(0x00,bytes_n)) FROM seq_0_to_16382 WHERE seq<kv_n;
END$$

CREATE OR REPLACE FUNCTION gg_attention_result(node_id INT,prob_id INT,pos_n INT,ratio_n INT,first_head INT,head_count INT)
RETURNS BLOB READS SQL DATA SQL SECURITY INVOKER
BEGIN
 IF pos_n=0 THEN
   RETURN (SELECT GROUP_CONCAT(REPEAT(v,ratio_n) ORDER BY h SEPARATOR '') FROM gg_history
           WHERE sid=CONNECTION_ID() AND node_n=node_id AND p=0);
 END IF;
 -- Decode each cached value vector once per group of query heads.
 -- Groups of three cover both the 3:1 and 6:1 installed models.
 IF MOD(ratio_n,3)=0 THEN
   RETURN (WITH weights AS (
     SELECT (head_n-first_head) DIV 3 AS grp,p,
       MAX(IF(MOD(head_n-first_head,3)=0,z,NULL)) w0,
       MAX(IF(MOD(head_n-first_head,3)=1,z,NULL)) w1,
       MAX(IF(MOD(head_n-first_head,3)=2,z,NULL)) w2
     FROM gg_prob WHERE sid=CONNECTION_ID() AND node_n=prob_id
       AND head_n>=first_head AND head_n<first_head+head_count
     GROUP BY grp,p
   ), coords AS (
     SELECT SQL_SMALL_RESULT w.grp,d.i,SUM(d.val*w.w0) a,SUM(d.val*w.w1) b,SUM(d.val*w.w2) c
     FROM weights w STRAIGHT_JOIN gg_history h ON h.sid=CONNECTION_ID()
       AND h.node_n=node_id AND h.h=(3*w.grp) DIV ratio_n AND h.p=w.p
     JOIN JSON_TABLE(VEC_TOTEXT(h.v),'$[*]' COLUMNS(i FOR ORDINALITY,val DOUBLE PATH '$')) d
     GROUP BY w.grp,d.i
   ), heads AS (
     SELECT grp,CONCAT(
       GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',a,']')) ORDER BY i SEPARATOR ''),
       GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',b,']')) ORDER BY i SEPARATOR ''),
       GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',c,']')) ORDER BY i SEPARATOR '')) head_v
     FROM coords GROUP BY grp
   ) SELECT GROUP_CONCAT(head_v ORDER BY grp SEPARATOR '') FROM heads);
 END IF;
 RETURN (SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',value_n,']')) ORDER BY head_n,i SEPARATOR '') FROM (
   SELECT gg_prob.head_n,d.i,SUM(d.val*gg_prob.z) AS value_n
   FROM gg_prob JOIN gg_history h ON h.sid=CONNECTION_ID() AND h.node_n=node_id AND h.h=(gg_prob.head_n-first_head) DIV ratio_n AND h.p=gg_prob.p
   JOIN JSON_TABLE(VEC_TOTEXT(h.v),'$[*]' COLUMNS(i FOR ORDINALITY,val DOUBLE PATH '$')) d
   WHERE gg_prob.sid=CONNECTION_ID() AND gg_prob.node_n=prob_id
     AND gg_prob.head_n>=first_head AND gg_prob.head_n<first_head+head_count GROUP BY gg_prob.head_n,d.i
 ) coords);
END$$

-- Project all ready linear nodes with the same input together. Every
-- projection uses the tensor binding captured when this graph was compiled.
CREATE OR REPLACE PROCEDURE gg_project_wave(level_n INT,source_n INT,delay_n BOOLEAN,x BLOB)
SQL SECURITY INVOKER
projection: BEGIN
 DECLARE cnt,total_n INT;
 DECLARE packet,results MEDIUMBLOB;
 SELECT g.cnt,g.total_n,g.packet INTO cnt,total_n,packet FROM gg_groups g
 WHERE g.wave=level_n AND g.a=source_n AND g.da=delay_n;
 IF packet IS NULL OR LENGTH(packet)<>cnt*6 THEN
   UPDATE gg_state JOIN gg_plan p ON p.id=gg_state.id
     SET gg_state.val=llm_project(p.tid,p.bid,x)
     WHERE p.wave=level_n AND p.a=source_n AND p.da=delay_n AND p.end_n IS NOT NULL;
   LEAVE projection;
 END IF;
 -- Small sibling groups cost more to publish than to compute locally.
 IF total_n*LENGTH(x)<8388608 THEN
   SET results=llm_local(0,CONCAT(CHAR(cnt),packet,x));
 ELSE
   SET results=llm_dispatch(0,CONCAT(CHAR(cnt),packet,x));
 END IF;
 IF results IS NULL OR LENGTH(results)<>4*total_n THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Incomplete graph projections';
 END IF;
 UPDATE gg_state s JOIN gg_plan p ON p.id=s.id SET s.val=SUBSTR(results,1+4*(p.end_n-p.w),4*p.w)
 WHERE p.wave=level_n AND p.a=source_n AND p.da=delay_n AND p.end_n IS NOT NULL;
 IF ROW_COUNT()<>cnt THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Incomplete graph projections'; END IF;
END$$

-- Split-half rotary embeddings for arbitrary even head widths.
CREATE OR REPLACE FUNCTION gg_rotate(v BLOB,pos_n INT,d INT,base_n DOUBLE)
RETURNS BLOB DETERMINISTIC NO SQL SQL SECURITY INVOKER
BEGIN
 IF pos_n=0 THEN RETURN v; END IF;
 RETURN (SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
   val*COS(angle_n)+partner*SIN(angle_n)*sign_n,']')) ORDER BY i SEPARATOR '') FROM (
    SELECT i,val,pos_n*POW(base_n,-2.0*(MOD(i-1,d DIV 2))/d) angle_n,
      IF(MOD(i-1,d)<d DIV 2,-1,1) sign_n,
      TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(v,4*(i-1+IF(MOD(i-1,d)<d DIV 2,d DIV 2,-(d DIV 2)))+1,4)),2))+0e0 partner
    FROM (SELECT seq+1 i,TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(v,1+4*seq,4)),2))+0e0 val
          FROM seq_0_to_16382 WHERE seq<LENGTH(v) DIV 4) j
 ) pairs_v);
END$$

-- Llama GGUF Q and K are permuted into consecutive rotary pairs.
CREATE OR REPLACE FUNCTION gg_rotate_pairs(v BLOB,pos_n INT,d INT,base_n DOUBLE)
RETURNS BLOB DETERMINISTIC NO SQL SQL SECURITY INVOKER
BEGIN
 IF pos_n=0 THEN RETURN v; END IF;
 RETURN (SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
   val*COS(angle_n)+partner*SIN(angle_n)*sign_n,']')) ORDER BY i SEPARATOR '') FROM (
    SELECT i,val,pos_n*POW(base_n,-2e0*MOD((i-1) DIV 2,d DIV 2)/d) angle_n,
      IF(i MOD 2=1,-1,1) sign_n,
      TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(v,4*((i-1) ^ 1)+1,4)),2))+0e0 partner
    FROM (SELECT seq+1 i,TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(v,1+4*seq,4)),2))+0e0 val
          FROM seq_0_to_16382 WHERE seq<LENGTH(v) DIV 4) j
 ) pairs_v);
END$$



-- One tick per input vector or token. The result is a packed FP32 vector
-- except for a vocabulary projection, which returns the greedy ID in 3 bytes.
CREATE OR REPLACE FUNCTION gg_run(token_n INT,input_v MEDIUMBLOB,last_wave INT,allow_fusion BOOLEAN,batch_ids VARBINARY(12))
RETURNS MEDIUMBLOB MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE cnt INT DEFAULT IFNULL(LENGTH(batch_ids) DIV 3,1);
 DECLARE j,start_pos,bid_n INT;
 DECLARE xs,ys,packed MEDIUMBLOB;
 DECLARE done,del_a,del_b,is_out BOOLEAN DEFAULT FALSE;
 DECLARE node_id,w_n,source_a,source_b,tid_n,level_n,pos_n,chosen INT;
 DECLARE fn,op_a VARCHAR(32);
 DECLARE x,y,z,result_v,act_a MEDIUMBLOB;
 DECLARE norm_n,base_n,eps_n DOUBLE;
 DECLARE d,heads_n,kv_n,bytes_n INT;
 DECLARE pick,adjacent_n,fuse_n,split_n BOOLEAN;
 DECLARE ops CURSOR FOR SELECT p.id,p.op,p.w,p.a,p.b,p.da,p.db,p.tid,p.wave,p.terminal,p.parent_op,p.dim_n,p.heads,p.kv,p.theta,p.eps,p.winner,p.fused,p.bid,p.row_split
   FROM gg_plan p WHERE last_wave IS NULL OR p.wave<=last_wave ORDER BY p.wave,p.id;
 DECLARE CONTINUE HANDLER FOR NOT FOUND SET done=TRUE;
 SET adjacent_n=(SELECT adjacent FROM gg_saved LIMIT 1);
 IF batch_ids IS NOT NULL AND (cnt NOT BETWEEN 2 AND 4 OR LENGTH(batch_ids)<>3*cnt
    OR last_wave IS NULL OR EXISTS(SELECT 1 FROM gg_plan WHERE feedback)) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid graph prefill batch';
 END IF;
 SET start_pos=(SELECT t FROM gg_clock),pos_n=start_pos+cnt-1;
 IF pos_n IS NULL OR pos_n>=(SELECT limit_n FROM gg_clock) THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Compile a fresh graph'; END IF;
 UPDATE gg_state SET prev_v=val,val=NULL,activation_v=NULL;
 DELETE FROM gg_score WHERE sid=CONNECTION_ID();
 DELETE FROM gg_prob WHERE sid=CONNECTION_ID();
 OPEN ops;
 execution: LOOP
   FETCH ops INTO node_id,fn,w_n,source_a,source_b,del_a,del_b,tid_n,level_n,is_out,op_a,d,heads_n,kv_n,base_n,eps_n,pick,fuse_n,bid_n,split_n;
   IF done THEN LEAVE execution; END IF;
   IF pick AND last_wave IS NOT NULL THEN ITERATE execution; END IF;
   SET x=NULL,y=NULL,z=NULL,act_a=NULL;
   IF source_a IS NOT NULL THEN
     SET x=(SELECT IF(del_a,prev_v,val) FROM gg_state WHERE id=source_a);
   END IF;
   IF source_b IS NOT NULL THEN
     SET y=(SELECT IF(del_b,prev_v,val) FROM gg_state WHERE id=source_b);
   END IF;
   IF (source_a IS NOT NULL AND x IS NULL) OR (source_b IS NOT NULL AND y IS NULL) THEN
     SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Graph predecessor has not finished';
   END IF;
   -- Token-major packed states. A projection gathers all row slices
   -- before any consumer can read its result.
   IF fn='linear' AND NOT pick AND (cnt>1 OR (split_n AND COALESCE(@llm_parallel,1))) THEN
     IF tid_n<0 OR bid_n<0 OR bid_n=2147483647 OR (cnt>1 AND w_n*LENGTH(x)<16777216) THEN
       SET z=gg_matrix_rows(tid_n,bid_n,x,LENGTH(x) DIV cnt,0,w_n);
     ELSE
       SET z=llm_dispatch(-1,CONCAT(CHAR(cnt),UNHEX(LPAD(HEX(tid_n),8,'0')),
             UNHEX(LPAD(HEX(COALESCE(bid_n+1,0)),8,'0')),UNHEX(LPAD(HEX(w_n),4,'0')),x));
     END IF;
     IF z IS NULL OR LENGTH(z)<>4*w_n*cnt THEN
       SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid matrix batch result';
     END IF;
     UPDATE gg_state SET val=z WHERE id=node_id;
     IF is_out THEN SET result_v=z; END IF;
     ITERATE execution;
   END IF;
   SET xs=x,ys=y,packed='',j=0;
   WHILE j<cnt DO
   SET pos_n=start_pos+j;
   IF cnt>1 THEN
     SET token_n=CONV(HEX(SUBSTR(batch_ids,1+3*j,3)),16,10),
         x=SUBSTR(xs,1+j*(LENGTH(xs) DIV cnt),LENGTH(xs) DIV cnt),
         y=SUBSTR(ys,1+j*(LENGTH(ys) DIV cnt),LENGTH(ys) DIV cnt);
   END IF;
   CASE fn
   WHEN 'input' THEN SET z=input_v;
   WHEN 'embedding' THEN SET z=(SELECT w FROM llm_mat WHERE tensor=tid_n AND r=token_n);
   WHEN 'identity' THEN SET z=x;
   WHEN 'linear' THEN
     IF pick THEN
       SET norm_n=VEC_DISTANCE_EUCLIDEAN(x,REPEAT(0x00,LENGTH(x)));
       SET chosen=(SELECT r FROM llm_mat WHERE tensor=tid_n
          ORDER BY IF(mag=0 OR norm_n=0,0,(1-VEC_DISTANCE_COSINE(w,x))*mag) DESC,r LIMIT 1);
       SET z=UNHEX(LPAD(HEX(chosen),6,'0'));
     ELSE
       SET z=(SELECT val FROM gg_state WHERE id=node_id);
       IF z IS NULL THEN
         CALL gg_project_wave(level_n,source_a,del_a,x);
         SET z=(SELECT val FROM gg_state WHERE id=node_id);
       END IF;
     END IF;
   WHEN 'rms' THEN
     SET norm_n=SQRT(POW(VEC_DISTANCE_EUCLIDEAN(x,REPEAT(0x00,LENGTH(x))),2)/w_n+eps_n);
     SET z=(SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
       (TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(x,1+4*s.i,4)),2))+0e0)*s.x/norm_n
      ,']')) ORDER BY s.i SEPARATOR '') FROM llm_small s WHERE s.tensor=tid_n);
   WHEN 'rope' THEN SET z=IF(adjacent_n,gg_rotate_pairs(x,pos_n,d,base_n),gg_rotate(x,pos_n,d,base_n));
   WHEN 'add' THEN
     SET z=(SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
       (TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(x,1+4*seq,4)),2))+0e0)+
       (TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(y,1+4*seq,4)),2))+0e0)
      ,']')) ORDER BY seq SEPARATOR '') FROM seq_0_to_16382 WHERE seq<w_n);
   WHEN 'mul' THEN
     IF op_a='silu' AND NOT del_a THEN
       SET act_a=(SELECT activation_v FROM gg_state WHERE id=source_a);
     END IF;
     IF act_a IS NULL THEN
       SET z=(SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
          IF(op_a='silu' AND NOT del_a,val/(1+EXP(GREATEST(-500,LEAST(500,-val)))),val)*
          (TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(y,4*i+1,4)),2))+0e0)
         ,']')) ORDER BY i SEPARATOR '') FROM (
          SELECT seq i,TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(x,1+4*seq,4)),2))+0e0 val
          FROM seq_0_to_16382 WHERE seq<w_n LIMIT 16383) coords);
     ELSE
       SET z=(SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',
          d.val*(TRIM(TRAILING ']' FROM SUBSTR(VEC_TOTEXT(SUBSTR(y,4*d.i-3,4)),2))+0e0)
         ,']')) ORDER BY d.i SEPARATOR '') FROM JSON_TABLE(act_a,'$[*]' COLUMNS(i FOR ORDINALITY,val DOUBLE PATH '$')) d);
     END IF;
   WHEN 'silu' THEN
     IF fuse_n AND allow_fusion THEN
       SET z=x;
     ELSE
     SET act_a=(SELECT CONCAT('[',GROUP_CONCAT(val/(1+EXP(GREATEST(-500,LEAST(500,-val)))) ORDER BY i),']')
       FROM JSON_TABLE(VEC_TOTEXT(x),'$[*]' COLUMNS(i FOR ORDINALITY,val DOUBLE PATH '$')) d);
     SET z=VEC_FROMTEXT(act_a);
     UPDATE gg_state SET activation_v=act_a WHERE id=node_id;
     END IF;
   WHEN 'relu' THEN
     SET z=(SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',GREATEST(0,val),']')) ORDER BY i SEPARATOR '')
       FROM JSON_TABLE(VEC_TOTEXT(x),'$[*]' COLUMNS(i FOR ORDINALITY,val DOUBLE PATH '$')) d);
   WHEN 'sigmoid' THEN
     SET z=(SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',1/(1+EXP(GREATEST(-500,LEAST(500,-val)))),']')) ORDER BY i SEPARATOR '')
       FROM JSON_TABLE(VEC_TOTEXT(x),'$[*]' COLUMNS(i FOR ORDINALITY,val DOUBLE PATH '$')) d);
   WHEN 'attention_scores' THEN
     SET bytes_n=d*4;
     CALL gg_remember(node_id,pos_n,y,bytes_n,kv_n);
     INSERT INTO gg_score(node_n,head_n,p,z) SELECT node_id,j*heads_n+seq,t.p,
       IF(t.mag=0 OR VEC_DISTANCE_EUCLIDEAN(SUBSTR(x,seq*bytes_n+1,bytes_n),REPEAT(0x00,bytes_n))=0,
          0,1-VEC_DISTANCE_COSINE(t.v,SUBSTR(x,seq*bytes_n+1,bytes_n)))
       *t.mag*VEC_DISTANCE_EUCLIDEAN(SUBSTR(x,seq*bytes_n+1,bytes_n),REPEAT(0x00,bytes_n))/SQRT(d)
       FROM seq_0_to_16382 JOIN gg_history t ON t.sid=CONNECTION_ID() AND t.node_n=node_id AND t.h=seq DIV (heads_n DIV kv_n) AND t.p<=pos_n WHERE seq<heads_n;
     SET z='';
   WHEN 'softmax' THEN
     IF op_a='attention_scores' THEN
       INSERT INTO gg_prob(node_n,head_n,p,z)
       SELECT node_id,head_n,p,e/SUM(e) OVER(PARTITION BY head_n) FROM (SELECT head_n,p,EXP(gg_score.z-MAX(gg_score.z) OVER(PARTITION BY head_n)) AS e
         FROM gg_score WHERE sid=CONNECTION_ID() AND node_n=source_a
           AND head_n>=j*w_n AND head_n<(j+1)*w_n) exps;
       SET z='';
     ELSE
       SET z=(WITH e AS (SELECT i,EXP(val-MAX(val) OVER()) AS v
         FROM JSON_TABLE(VEC_TOTEXT(x),'$[*]' COLUMNS(i FOR ORDINALITY,val DOUBLE PATH '$')) d),
         probs AS (SELECT i,v/SUM(v) OVER() AS prob FROM e)
         SELECT GROUP_CONCAT(VEC_FROMTEXT(CONCAT('[',prob,']')) ORDER BY i SEPARATOR '') FROM probs);
     END IF;
   WHEN 'attention_values' THEN
     SET bytes_n=d*4;
     CALL gg_remember(node_id,pos_n,y,bytes_n,kv_n);
     SET z=gg_attention_result(node_id,source_a,pos_n,heads_n DIV kv_n,j*heads_n,heads_n);
   ELSE SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unsupported graph node';
   END CASE;
   IF z IS NULL OR LENGTH(z)<>CASE WHEN pick THEN 3
     WHEN fn='attention_scores' OR (fn='softmax' AND op_a='attention_scores') THEN 0
     ELSE 4*w_n END THEN
     SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid graph result width';
   END IF;
   IF cnt>1 THEN SET packed=CONCAT(packed,z); END IF;
   SET j=j+1;
   END WHILE;
   IF cnt>1 THEN SET z=packed; END IF;
   UPDATE gg_state SET val=z WHERE id=node_id;
   IF is_out THEN SET result_v=z; END IF;
 END LOOP;
 CLOSE ops;
 UPDATE gg_clock SET t=t+cnt;
 RETURN result_v;
END$$
CREATE OR REPLACE FUNCTION gg_tick(token_n INT,input_v MEDIUMBLOB,last_wave INT,allow_fusion BOOLEAN)
RETURNS MEDIUMBLOB MODIFIES SQL DATA SQL SECURITY INVOKER
RETURN gg_run(token_n,input_v,last_wave,allow_fusion,NULL)$$
CREATE OR REPLACE FUNCTION gg_step(token_n INT,input_v MEDIUMBLOB)
RETURNS MEDIUMBLOB MODIFIES SQL DATA SQL SECURITY INVOKER
RETURN gg_tick(token_n,input_v,NULL,FALSE)$$
DELIMITER ;
DELIMITER $$
CREATE OR REPLACE FUNCTION llm(prompt MEDIUMTEXT CHARSET utf8mb4)
RETURNS MEDIUMTEXT CHARSET utf8mb4 MODIFIES SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE ids,x,answer_b MEDIUMBLOB DEFAULT '';
 DECLARE i,t,n INT DEFAULT 0;
 DECLARE batch_n INT DEFAULT COALESCE(@llm_batch,4);
 DECLARE chunk_n,keep_n,prefill_wave INT;
 DECLARE reuse_n BOOLEAN DEFAULT FALSE;
 DECLARE fast BOOLEAN DEFAULT TRUE;
 DECLARE cap INT DEFAULT COALESCE(@llm_max_tokens,8192);
 DECLARE profile_n VARCHAR(64) DEFAULT (SELECT txt FROM gg_meta WHERE k='tokenizer.ggml.pre');
 DECLARE text2sql BOOLEAN DEFAULT EXISTS(SELECT 1 FROM gg_model WHERE id=1 AND digest='111ba3a5fd8301d6926045fd87086eaa4f1804c6c52ea2281f11e5c9862459e8');
 DECLARE ctx INT DEFAULT (SELECT context_n FROM gg_settings);
 DECLARE eos INT DEFAULT (SELECT txt FROM gg_meta WHERE k='tokenizer.ggml.eos_token_id');
 DECLARE opening,closing BINARY(3);
 DECLARE template_s,system_s TEXT CHARSET utf8mb4;
 IF NOT EXISTS(SELECT 1 FROM gg_meta WHERE k='tokenizer.ggml.model' AND txt='gpt2')
    OR profile_n IS NULL OR profile_n NOT IN ('smollm','qwen2') OR eos IS NULL
    OR NOT EXISTS(SELECT 1 FROM llm_merge) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Missing or unsupported BPE dictionary';
 END IF;
 IF profile_n='qwen2' AND NOT text2sql AND NOT EXISTS(SELECT 1 FROM gg_model WHERE id=1
    AND digest='a579334a7b19838b19f7855252b6bc08b012b46e338cf1494a88e77509cfe4d9') THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unknown Qwen chat profile';
 END IF;
 IF batch_n NOT BETWEEN 1 AND 4 THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected batch size 1..4'; END IF;
 IF COALESCE(@llm_engine,'auto') NOT IN ('auto','graph') THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected auto or graph engine';
 END IF;
 CALL gg_build((SELECT IF(COUNT(*)=1,MIN(o.id),NULL) FROM gg_op o
    WHERE o.op='linear' AND EXISTS(SELECT 1 FROM gg_op e JOIN gg_tensor t ON e.weight_id=t.id
    WHERE e.op='embedding' AND t.rows_n=o.width_n)),TRUE);
 IF NOT EXISTS(SELECT 1 FROM gg_plan WHERE terminal AND winner AND op='linear')
   OR NOT EXISTS(SELECT 1 FROM gg_plan WHERE op='embedding')
   OR EXISTS(SELECT 1 FROM gg_plan WHERE op='input') THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='llm requires a vocabulary projection and token embeddings';
 END IF;
 BEGIN
   DECLARE CONTINUE HANDLER FOR SQLSTATE '45000' SET fast=FALSE;
   CALL llm_check_schedule();
 END;
 IF profile_n<>'qwen2' OR COALESCE(@llm_engine,'auto')='graph' OR NOT EXISTS(SELECT 1 FROM gg_saved WHERE rope_dim=128 AND theta=1000000 AND epsilon=1e-6 AND context_n=32768) THEN SET fast=FALSE; END IF;
 SET @llm_last_engine=IF(fast,'compiled','graph');
 SET @llm_slices=0,@llm_fallbacks=0,@gg_batches=0;
 IF profile_n='qwen2' THEN SET cap=llm_budget(1,cap);
 ELSEIF cap<1 OR cap>ctx THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid generation budget';
 END IF;
 SET ids=llm_tokenize(prompt);
 IF COALESCE(@llm_raw,0)=0 THEN
   SET opening=(SELECT UNHEX(LPAD(HEX(token_id),6,'0')) FROM gg_vocab WHERE piece='<|im_start|>'),
       closing=(SELECT UNHEX(LPAD(HEX(token_id),6,'0')) FROM gg_vocab WHERE piece='<|im_end|>');
   IF opening IS NULL OR closing IS NULL THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Missing chat tokens'; END IF;
   IF profile_n='smollm' THEN
     SET template_s=(SELECT txt FROM gg_meta WHERE k='tokenizer.chat_template');
     IF NOT (SHA2(template_s,256) <=> '872be49dbb638044ad01b60388f48d469ff2980e5f0dccdc22ec907db54d0788') THEN
       SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unknown SmolLM chat template. Use raw mode';
     END IF;
     SET system_s=SUBSTRING_INDEX(SUBSTRING_INDEX(template_s,'<|im_start|>',2),'<|im_start|>',-1);
     SET system_s=SUBSTRING_INDEX(system_s,'<|im_end|>',1);
     SET ids=CONCAT(opening,llm_tokenize(system_s),closing,llm_tokenize(CHAR(10)),
       opening,llm_tokenize(CONCAT('user',CHAR(10),prompt)),closing,llm_tokenize(CHAR(10)),
       opening,llm_tokenize(CONCAT('assistant',CHAR(10))));
   ELSEIF text2sql THEN
     SET ids=CONCAT(opening,llm_tokenize(CONCAT('system',CHAR(10),
       'You are an expert SQL query writer. Return ONLY valid MariaDB SQL with no markdown.')),
       closing,llm_tokenize(CHAR(10)),opening,llm_tokenize(CONCAT('user',CHAR(10))),ids,
       closing,llm_tokenize(CHAR(10)),opening,llm_tokenize(CONCAT('assistant',CHAR(10))));
   ELSE
     SET ids=CONCAT(opening,llm_tokenize(CONCAT('user',CHAR(10))),ids,closing,llm_tokenize(CHAR(10)),
       opening,llm_tokenize(CONCAT('assistant',CHAR(10))));
   END IF;
 END IF;
 SET @llm_prompt_tokens=LENGTH(ids) DIV 3;
 IF @llm_prompt_tokens>=ctx THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='No context left for generation'; END IF;
 SET cap=LEAST(cap,ctx-@llm_prompt_tokens);
 DELETE FROM llm_kv WHERE sid=CONNECTION_ID();
 -- Reuse only complete token positions. Recompute the final prompt
 -- position because its hidden state is required for the output projection.
 SET keep_n=LEAST(LENGTH(ids) DIV 3,1024);
 IF NOT fast THEN
   -- Future positions can only read KV history or explicit delayed edges.
   SELECT COALESCE(MAX(wave),-1) INTO prefill_wave FROM gg_plan
     WHERE feedback OR op IN ('attention_scores','attention_values');
   -- Delayed edges need the previous position. Shared SiLU activations
   -- retain their scalar path to preserve intermediate precision.
   IF EXISTS(SELECT 1 FROM gg_plan WHERE feedback OR (op='silu' AND NOT fused)) THEN
     SET batch_n=1;
   END IF;
   SET reuse_n=COALESCE(@llm_cache,1) AND NOT EXISTS(SELECT 1 FROM gg_plan WHERE feedback);
   IF reuse_n THEN
     CREATE TEMPORARY TABLE IF NOT EXISTS gg_keep(
       node_n INT,p INT,h INT,v BLOB,mag DOUBLE,PRIMARY KEY(p,node_n,h)
     ) ENGINE=InnoDB;
     CREATE TEMPORARY TABLE IF NOT EXISTS gg_tokens(p INT PRIMARY KEY,token_b BINARY(3)) ENGINE=InnoDB;
     SELECT LEAST(COALESCE(MIN(IF(token_b<>SUBSTR(ids,1+3*p,3),p,NULL)),COUNT(*)),
        @llm_prompt_tokens-1) INTO i FROM gg_tokens;
     IF i>0 THEN
       INSERT INTO gg_history(node_n,p,h,v,mag)
         SELECT node_n,p,h,v,mag FROM gg_keep WHERE p<i;
       UPDATE gg_clock SET t=i;
     END IF;
   ELSE
     DROP TEMPORARY TABLE IF EXISTS gg_keep,gg_tokens;
   END IF;
 END IF;
 IF fast AND COALESCE(@llm_cache,1) THEN
   CREATE TEMPORARY TABLE IF NOT EXISTS llm_prefix (
     stage INT,p INT,h INT,key_v VARBINARY(512),mag DOUBLE,value_v VARBINARY(512),
     token_b BINARY(3),PRIMARY KEY(stage,h,p)
   ) ENGINE=InnoDB;
   SELECT LEAST(COALESCE(MIN(IF(token_b<>SUBSTR(ids,1+3*p,3),p,NULL)),COUNT(*)),
                LENGTH(ids) DIV 3-1) INTO i
     FROM llm_prefix WHERE stage=0 AND h=0;
   IF i>0 THEN
     INSERT INTO llm_kv SELECT stage,p,h,key_v,mag,value_v,CONNECTION_ID()
       FROM llm_prefix WHERE p<i;
   END IF;
 ELSE
   DROP TEMPORARY TABLE IF EXISTS llm_prefix;
 END IF;
 SET @llm_reused_tokens=i;
 generation: LOOP
   IF fast THEN
     SET chunk_n=LEAST(batch_n,LENGTH(ids) DIV 3-i);
     IF text2sql AND batch_n>1 AND LENGTH(ids) DIV 3-i BETWEEN 5 AND 256 THEN
       SET chunk_n=LENGTH(ids) DIV 3-i;
       SET x=llm_prefill_prompt(ids,i,batch_n);
     ELSEIF chunk_n=1 THEN
       SET t=CONV(HEX(SUBSTR(ids,1+3*i,3)),16,10);
       SET x=llm_step(t,i,28);
     ELSE
       SET x=llm_prefill(ids,i,chunk_n);
     END IF;
     SET i=i+chunk_n;
     IF 3*i=LENGTH(ids) THEN SET t=llm_winner(llm_norm(505,x)); END IF;
   ELSEIF batch_n>1 AND @llm_prompt_tokens-i>2 THEN
     SET chunk_n=LEAST(batch_n,@llm_prompt_tokens-i-1);
     SET x=gg_run(NULL,NULL,prefill_wave,TRUE,SUBSTR(ids,1+3*i,3*chunk_n));
     SET i=i+chunk_n,@gg_batches=@gg_batches+1;
   ELSE
     SET x=gg_tick(CONV(HEX(SUBSTR(ids,1+3*i,3)),16,10),NULL,
       IF(i+1<@llm_prompt_tokens,prefill_wave,NULL),TRUE);
     SET t=CONV(HEX(x),16,10),i=i+1;
   END IF;
   IF 3*i=LENGTH(ids) THEN
     IF t=eos OR (profile_n='qwen2' AND t IN (151643,151644)) THEN LEAVE generation; END IF;
     SET answer_b=CONCAT(answer_b,llm_piece(t)),n=n+1;
     IF n>=cap THEN LEAVE generation; END IF;
     SET ids=CONCAT(ids,UNHEX(LPAD(HEX(t),6,'0')));
   END IF;
 END LOOP;
 SET @llm_output_tokens=n,@llm_hit_limit=(n>=cap);
 IF reuse_n THEN
   DELETE FROM gg_tokens WHERE p>=@llm_reused_tokens;
   DELETE FROM gg_keep WHERE p>=@llm_reused_tokens;
   INSERT INTO gg_keep SELECT node_n,p,h,v,mag FROM gg_history
     WHERE sid=CONNECTION_ID() AND p>=@llm_reused_tokens AND p<keep_n;
   INSERT INTO gg_tokens SELECT seq,SUBSTR(ids,1+3*seq,3)
     FROM seq_0_to_1023 WHERE seq>=@llm_reused_tokens AND seq<keep_n;
 END IF;
 IF NOT fast THEN CALL gg_clear(); END IF;
 IF fast AND COALESCE(@llm_cache,1) THEN
   DELETE FROM llm_prefix;
   INSERT INTO llm_prefix
     SELECT stage,p,h,key_v,mag,value_v,SUBSTR(ids,1+3*p,3)
     FROM llm_kv WHERE sid=CONNECTION_ID() AND p<keep_n;
 END IF;
 DELETE FROM llm_kv WHERE sid=CONNECTION_ID();
 WHILE HEX(RIGHT(answer_b,3)) REGEXP '^([0-9A-F]{2})*([CD][0-9A-F]|E[0-9A-F]([89AB][0-9A-F])?|F[0-4]([89AB][0-9A-F]){0,2})$' DO
   SET answer_b=LEFT(answer_b,LENGTH(answer_b)-1);
 END WHILE;
 RETURN CONVERT(answer_b USING utf8mb4);
END$$
DELIMITER ;
