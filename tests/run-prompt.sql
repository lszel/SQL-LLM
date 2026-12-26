-- Deterministic execution test without inference. Run on a disposable instance.
-- The unique name avoids touching an existing routine.
SET @test_name=CONCAT('demo_',REPLACE(UUID(),'-',''));
CALL run_generated(CONCAT('DELIMITER //',CHAR(10),
  'CREATE PROCEDURE ',@test_name,'(IN n INT) BEGIN SELECT 2 * n AS result; END; //',
  CHAR(10),'DELIMITER ;'));
CALL run_generated(CONCAT('CALL ',@test_name,'(21);'));
CALL run_generated(CONCAT('CALL ',@test_name,'(-3);'));
CALL run_generated(CONCAT('DROP PROCEDURE ',@test_name,';'));
SELECT COUNT(*) AS remaining FROM information_schema.routines
  WHERE routine_schema='gguf' AND routine_name=@test_name;
