-- Fresh connection to the text2sql instance. The result should be 7.
SET NAMES utf8mb4;
SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET @llm_cache=1,@llm_threads=16,@ts=NOW(6);
CALL ask_db('How many customers are there?');
SELECT @llm_last_engine AS engine,@llm_prompt_tokens AS input_tokens,
       @llm_output_tokens AS output_tokens,@llm_fallbacks AS retries,
       TIMESTAMPDIFF(MICROSECOND,@ts,NOW(6))/1e6 AS seconds;
CALL shop.run_select('SELECT COUNT(id) AS customer_count FROM customers');
