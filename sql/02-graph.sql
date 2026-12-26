-- Block coordinates remain stable across imports. Materialize individual scalars only on demand.
DELIMITER $$
CREATE OR REPLACE FUNCTION gg_bytes(start_byte BIGINT, len_n INT) RETURNS LONGBLOB
READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE b LONGBLOB;
 DECLARE at_n INT DEFAULT start_byte MOD 16777216;
 DECLARE part_n INT DEFAULT start_byte DIV 16777216;
 IF len_n NOT BETWEEN 1 AND 16777216 OR start_byte<0 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid byte range';
 END IF;
 SET b=(SELECT SUBSTR(payload,1+at_n,len_n) FROM gg_chunk WHERE part=part_n);
 IF OCTET_LENGTH(b)<len_n THEN
   SET b=CONCAT(b,(SELECT LEFT(payload,len_n-OCTET_LENGTH(b)) FROM gg_chunk WHERE part=part_n+1));
 END IF;
 IF b IS NULL OR OCTET_LENGTH(b)<>len_n THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Missing model bytes'; END IF;
 RETURN b;
END$$
CREATE OR REPLACE FUNCTION gg_half(b BINARY(2)) RETURNS DOUBLE DETERMINISTIC NO SQL
BEGIN
 DECLARE n INT DEFAULT gg_uint(b);
 DECLARE e INT DEFAULT n DIV 1024 MOD 32;
 IF e=31 THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Nonfinite fp16'; END IF;
 RETURN IF(n>=32768,-1,1)*(n MOD 1024+IF(e=0,0,1024))*POW(2,GREATEST(e,1)-25);
END$$
CREATE OR REPLACE FUNCTION gg_decode(b VARBINARY(256), kind_n INT, i INT)
RETURNS DOUBLE DETERMINISTIC NO SQL
BEGIN
 DECLARE lo,hi,scale_n,group_n INT;
 IF kind_n=0 THEN RETURN gg_float32_le(b); END IF;
 IF kind_n=1 THEN RETURN gg_half(b); END IF;
 IF kind_n=30 THEN RETURN gg_float32_le(CONCAT(0x0000,b)); END IF;
 IF kind_n=8 THEN
   SET lo=ASCII(SUBSTR(b,3+i,1));
   RETURN gg_half(LEFT(b,2))*IF(lo<128,lo,lo-256);
 END IF;
 IF kind_n=6 THEN
   SET lo=(ASCII(SUBSTR(b,7+i MOD 16,1)) >> (4*(i DIV 16))) & 15;
   SET hi=(ASCII(SUBSTR(b,3+i DIV 8,1)) >> (i MOD 8)) & 1;
   RETURN gg_half(LEFT(b,2))*(lo+16*hi-16);
 END IF;
 IF kind_n=14 THEN
   SET group_n=i DIV 128;
   SET lo=(ASCII(SUBSTR(b,1+group_n*64+i MOD 64,1)) >> (4*(i DIV 64 MOD 2))) & 15;
   SET hi=(ASCII(SUBSTR(b,129+group_n*32+i MOD 32,1)) >> (2*(i DIV 32 MOD 4))) & 3;
   SET scale_n=ASCII(SUBSTR(b,193+i DIV 16,1));
   RETURN gg_half(RIGHT(b,2))*IF(scale_n>=128,scale_n-256,scale_n)*(lo+16*hi-32);
 END IF;
 SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='No decoder for this type';
END$$
DELIMITER ;
CREATE TABLE IF NOT EXISTS gg_settings(
 singleton INT PRIMARY KEY CHECK(singleton=1),
 rope_dim INT NOT NULL CHECK(rope_dim BETWEEN 2 AND 16382 AND rope_dim MOD 2=0),
 theta DOUBLE NOT NULL CHECK(theta>0),epsilon DOUBLE NOT NULL CHECK(epsilon>0),
 context_n INT NOT NULL CHECK(context_n>0)
) ENGINE=InnoDB;
INSERT IGNORE INTO gg_settings VALUES(1,128,1000000,1e-6,32768);
-- Each operator is a vertex. Parameter references are tensor IDs, never copied values.
CREATE TABLE IF NOT EXISTS gg_op (
 id INT PRIMARY KEY, op VARCHAR(32) NOT NULL, width_n INT NOT NULL,
 weight_id INT REFERENCES gg_tensor(id), bias_id INT REFERENCES gg_tensor(id)
) ENGINE=InnoDB;
CREATE TABLE IF NOT EXISTS gg_link (
 src INT REFERENCES gg_op(id), dst INT REFERENCES gg_op(id), input_no INT,
 PRIMARY KEY(dst,input_no)
) ENGINE=InnoDB;
DELIMITER $$
CREATE OR REPLACE PROCEDURE gg_vertex(IN dest INT, IN fn VARCHAR(32), IN width_out INT,
 IN a INT, IN b INT, IN tensor_base VARCHAR(128), IN has_bias BOOLEAN)
BEGIN
 DECLARE w,bi INT;
 IF tensor_base IS NOT NULL THEN
   SET w=(SELECT id FROM gg_tensor WHERE tensor_name=CONCAT(tensor_base,'.weight'));
   IF has_bias THEN SET bi=(SELECT id FROM gg_tensor WHERE tensor_name=CONCAT(tensor_base,'.bias')); END IF;
   IF w IS NULL OR (has_bias AND bi IS NULL) THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Tensor missing'; END IF;
 END IF;
 INSERT INTO gg_op VALUES(dest,fn,width_out,w,bi);
 IF a IS NOT NULL THEN INSERT INTO gg_link VALUES(a,dest,1); END IF;
 IF b IS NOT NULL THEN INSERT INTO gg_link VALUES(b,dest,2); END IF;
END$$
-- Caller owns the transaction. Only dense, split-QKV, full-RoPE decoders.
CREATE OR REPLACE FUNCTION gg_param(key_n VARCHAR(200),fallback DOUBLE)
RETURNS DOUBLE READS SQL DATA SQL SECURITY INVOKER
BEGIN
 DECLARE num DOUBLE;
 IF EXISTS(SELECT 1 FROM gg_meta WHERE k=key_n) THEN
   SELECT txt+0e0 INTO num FROM gg_meta WHERE k=key_n AND kind IN(4,6);
   IF num IS NULL OR num<=0 OR (num<>FLOOR(num) AND key_n NOT LIKE '%.layer_norm_rms_epsilon' AND key_n NOT LIKE '%.freq_base') THEN
     SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid GGUF model parameter';
   END IF;
   RETURN num;
 END IF;
 IF fallback IS NULL THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Missing required GGUF model parameter'; END IF;
 RETURN fallback;
END$$
CREATE OR REPLACE PROCEDURE gg_decoder()
SQL SECURITY INVOKER
BEGIN
 DECLARE i,n INT DEFAULT 0;
 DECLARE pre,arch,prefix_n,out_name VARCHAR(64);
 DECLARE hidden_n,ff_n,blocks_n,heads_n,kv_n,kd,vd,q_n,k_n,v_n,vocab_n,ctx INT;
 DECLARE eps,base_n DOUBLE;
 SET arch=(SELECT architecture FROM gg_model WHERE id=1 AND status='indexed');
 IF arch IS NULL OR BINARY arch NOT IN ('llama','qwen2') OR EXISTS(SELECT 1 FROM gg_op)
    OR EXISTS(SELECT 1 FROM gg_tensor WHERE kind NOT IN(0,1,6,8,14,30) OR cols<1 OR rows_n<1) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expected indexed dense llama/qwen2, empty graph and F32/F16/BF16/Q5_0/Q8_0/Q6_K tensors';
 END IF;
 SET prefix_n=CONCAT(arch,'.');
 IF EXISTS(SELECT 1 FROM gg_meta WHERE k LIKE CONCAT(prefix_n,'rope.scaling.%') AND NOT (k=CONCAT(prefix_n,'rope.scaling.type') AND txt='none')
    OR k IN(CONCAT(prefix_n,'attention.sliding_window'),CONCAT(prefix_n,'expert_count'),CONCAT(prefix_n,'rope.scale_linear'),
             CONCAT(prefix_n,'attention.scale'),CONCAT(prefix_n,'logit_scale'))) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unsupported scaling, windowed attention or expert model';
 END IF;
 SET hidden_n=gg_param(CONCAT(prefix_n,'embedding_length'),NULL),
     ff_n=gg_param(CONCAT(prefix_n,'feed_forward_length'),NULL),
     blocks_n=gg_param(CONCAT(prefix_n,'block_count'),NULL),
     heads_n=gg_param(CONCAT(prefix_n,'attention.head_count'),NULL),
     kv_n=gg_param(CONCAT(prefix_n,'attention.head_count_kv'),heads_n),
     kd=gg_param(CONCAT(prefix_n,'attention.key_length'),hidden_n/heads_n),
     vd=gg_param(CONCAT(prefix_n,'attention.value_length'),kd),
     ctx=gg_param(CONCAT(prefix_n,'context_length'),NULL),
     base_n=gg_param(CONCAT(prefix_n,'rope.freq_base'),10000),
     eps=gg_param(CONCAT(prefix_n,'attention.layer_norm_rms_epsilon'),NULL);
 SET vocab_n=(SELECT rows_n FROM gg_tensor WHERE tensor_name='token_embd.weight' AND cols=hidden_n),
     out_name=IF(EXISTS(SELECT 1 FROM gg_tensor WHERE tensor_name='output.weight'),'output','token_embd');
 IF vocab_n IS NULL OR vocab_n>16777216 OR heads_n MOD kv_n<>0 OR kd MOD 2<>0
    OR (hidden_n MOD heads_n<>0 AND NOT EXISTS(SELECT 1 FROM gg_meta WHERE k=CONCAT(prefix_n,'attention.key_length')))
    OR gg_param(CONCAT(prefix_n,'rope.dimension_count'),kd)<>kd
    OR GREATEST(hidden_n,ff_n,kd*heads_n,vd*heads_n)>16383 OR blocks_n>1000 THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unsupported GGUF dimensions or partial rotary embedding';
 END IF;
 SET q_n=kd*heads_n,k_n=kd*kv_n,v_n=vd*kv_n;
 -- Normalize the FP32 spelling of the original Qwen epsilon.
 IF eps=gg_float32_le(0xBD378635) THEN SET eps=1e-6; END IF;
 REPLACE INTO gg_settings VALUES(1,kd,base_n,eps,ctx);
   CALL gg_vertex(0,'embedding',hidden_n,NULL,NULL,'token_embd',FALSE);
   WHILE i<blocks_n DO
     SET pre=CONCAT('blk.',i,'.');
     CALL gg_vertex(n+1,'rms',hidden_n,n,NULL,CONCAT(pre,'attn_norm'),FALSE);
     CALL gg_vertex(n+2,'linear',q_n,n+1,NULL,CONCAT(pre,'attn_q'),arch='qwen2');
     CALL gg_vertex(n+3,'linear',k_n,n+1,NULL,CONCAT(pre,'attn_k'),arch='qwen2');
     CALL gg_vertex(n+4,'linear',v_n,n+1,NULL,CONCAT(pre,'attn_v'),arch='qwen2');
     CALL gg_vertex(n+5,'rope',q_n,n+2,NULL,NULL,FALSE);
     CALL gg_vertex(n+6,'rope',k_n,n+3,NULL,NULL,FALSE);
     CALL gg_vertex(n+7,'attention_scores',heads_n,n+5,n+6,NULL,FALSE);
     CALL gg_vertex(n+8,'softmax',heads_n,n+7,NULL,NULL,FALSE);
     CALL gg_vertex(n+9,'attention_values',heads_n*vd,n+8,n+4,NULL,FALSE);
     CALL gg_vertex(n+10,'linear',hidden_n,n+9,NULL,CONCAT(pre,'attn_output'),FALSE);
     CALL gg_vertex(n+11,'add',hidden_n,n,n+10,NULL,FALSE);
     CALL gg_vertex(n+12,'rms',hidden_n,n+11,NULL,CONCAT(pre,'ffn_norm'),FALSE);
     CALL gg_vertex(n+13,'linear',ff_n,n+12,NULL,CONCAT(pre,'ffn_gate'),FALSE);
     CALL gg_vertex(n+14,'silu',ff_n,n+13,NULL,NULL,FALSE);
     CALL gg_vertex(n+15,'linear',ff_n,n+12,NULL,CONCAT(pre,'ffn_up'),FALSE);
     CALL gg_vertex(n+16,'mul',ff_n,n+14,n+15,NULL,FALSE);
     CALL gg_vertex(n+17,'linear',hidden_n,n+16,NULL,CONCAT(pre,'ffn_down'),FALSE);
     CALL gg_vertex(n+18,'add',hidden_n,n+11,n+17,NULL,FALSE);
     SET n=n+18,i=i+1;
   END WHILE;
   CALL gg_vertex(n+1,'rms',hidden_n,n,NULL,'output_norm',FALSE);
   CALL gg_vertex(n+2,'linear',vocab_n,n+1,NULL,out_name,FALSE);
   IF EXISTS(SELECT 1 FROM gg_tensor t WHERE NOT EXISTS(SELECT 1 FROM gg_op o WHERE t.id IN(o.weight_id,o.bias_id)))
     OR EXISTS(SELECT 1 FROM gg_op o JOIN gg_link l ON l.dst=o.id
      JOIN gg_op s ON s.id=l.src JOIN gg_tensor t ON t.id=o.weight_id
      WHERE o.op='linear' AND (s.width_n<>t.cols OR o.width_n<>t.rows_n)) THEN
     SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Unbound tensor or matrix shape mismatch';
   END IF;

 IF EXISTS(SELECT 1 FROM gg_op o JOIN gg_tensor t ON t.id=o.weight_id
   WHERE o.op='rms' AND (t.cols<>o.width_n OR t.rows_n<>1 OR t.kind NOT IN (0,1,30)))
 OR EXISTS(SELECT 1 FROM gg_op o JOIN gg_tensor t ON t.id=o.bias_id
   WHERE t.cols<>o.width_n OR t.rows_n<>1 OR t.kind NOT IN (0,1,30)) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Invalid decoder normalization or bias';
 END IF;
END$$
DELIMITER ;
CREATE TABLE IF NOT EXISTS gg_vocab (
  token_id INT PRIMARY KEY, piece VARBINARY(1024) NOT NULL, INDEX(piece)
) ENGINE=InnoDB;
DELIMITER $$
CREATE OR REPLACE PROCEDURE gg_load_vocab()
BEGIN
 DECLARE b LONGBLOB;
 DECLARE piece_bytes VARBINARY(1024);
 DECLARE p,sz,i,n INT DEFAULT 0;
 IF @@in_transaction OR EXISTS(SELECT 1 FROM gg_vocab) THEN
   SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Requires fresh vocabulary and autocommit';
 END IF;
 SELECT gg_bytes(pos,nbytes),items INTO b,n FROM gg_meta WHERE k='tokenizer.ggml.tokens';
 IF b IS NULL THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Missing vocabulary'; END IF;
 BEGIN
   DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
   START TRANSACTION;
   WHILE i<n DO
     SET sz=gg_uint(SUBSTR(b,p+1,8)),p=p+8;
     SET piece_bytes=SUBSTR(b,p+1,sz);
     INSERT INTO gg_vocab VALUES(i,piece_bytes);
     SET p=p+sz,i=i+1;
   END WHILE;
   COMMIT;
 END;
END$$
DELIMITER ;

CREATE OR REPLACE VIEW gg_schedule AS
SELECT o.id,o.op,o.width_n,l.src AS a,r.src AS b,t.pos,t.nbytes,t.kind,t.cols,
       bi.pos AS bias_pos,bi.nbytes AS bias_len
FROM gg_op o LEFT JOIN gg_link l ON l.dst=o.id AND l.input_no=1
 LEFT JOIN gg_link r ON r.dst=o.id AND r.input_no=2
 LEFT JOIN gg_tensor t ON t.id=o.weight_id LEFT JOIN gg_tensor bi ON bi.id=o.bias_id;
