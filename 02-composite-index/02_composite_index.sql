-- 02_composite_index.sql

USE dba_portfolio_perf;

-- 0) 측정 환경 확인

SELECT @@innodb_buffer_pool_size / 1024 / 1024 AS buffer_pool_mb;

SELECT
    table_name,
    ROUND(data_length  / 1024 / 1024, 1) AS data_mb,
    ROUND(index_length / 1024 / 1024, 1) AS index_mb,
    table_rows
FROM information_schema.tables
WHERE table_schema = 'dba_portfolio_perf'
  AND table_name   = 'orders';

-- 1) 데이터 분포 확인
-- 인덱스 효과는 선택도에 좌우되므로 먼저 분포를 확인한다.

SELECT
    order_status,
    COUNT(*) AS cnt,
    ROUND(COUNT(*) * 100.0 / (SELECT COUNT(*) FROM orders), 2) AS pct
FROM orders
GROUP BY order_status
ORDER BY cnt DESC;

-- 측정에 사용할 회원의 주문 건수
SELECT COUNT(*) AS member_1_total      FROM orders WHERE member_id = 1;

-- 그중 조건에 맞는 건수 
SELECT COUNT(*) AS member_1_delivered  FROM orders
WHERE member_id = 1 AND order_status = '배송완료';


-- 2) 현재 인덱스 확인

SHOW INDEX FROM orders;

-- 3) 1단계 : FK 자동 인덱스만 있는 상태

EXPLAIN
SELECT * FROM orders
WHERE member_id = 1 AND order_status = '배송완료';

-- 워밍업
EXPLAIN ANALYZE
SELECT * FROM orders
WHERE member_id = 1 AND order_status = '배송완료';

-- 기록용
EXPLAIN ANALYZE
SELECT * FROM orders
WHERE member_id = 1 AND order_status = '배송완료';


-- 4) 복합 인덱스 생성

CREATE INDEX idx_orders_member_status
    ON orders(member_id, order_status);

-- 통계 갱신
ANALYZE TABLE orders;

SHOW INDEX FROM orders;

-- 5) 2단계 : 복합 인덱스 적용 후

EXPLAIN
SELECT * FROM orders
WHERE member_id = 1 AND order_status = '배송완료';

-- 5회 측정하고 중앙값을 기록한다.
EXPLAIN ANALYZE
SELECT * FROM orders
WHERE member_id = 1 AND order_status = '배송완료';


-- 6) 3단계 : 커버링 인덱스

-- 인덱스를 새로 만들지 않는다. SELECT 목록만 바꾼다.
-- 인덱스에 들어있는 컬럼은 member_id, order_status, order_id 세 개다.
-- (order_id 는 PK이므로 세컨더리 인덱스 리프에 자동 포함된다)

EXPLAIN
SELECT order_id, member_id, order_status FROM orders
WHERE member_id = 1 AND order_status = '배송완료';

-- 5회 측정하고 중앙값을 기록한다.
EXPLAIN ANALYZE
SELECT order_id, member_id, order_status FROM orders
WHERE member_id = 1 AND order_status = '배송완료';


-- 7) 디스크 읽기 횟수 확인

-- 시간만 재면 "왜 느린지"를 알 수 없다.
-- 쿼리가 디스크까지 갔는지를 버퍼 풀 카운터로 확인한다.
--   Innodb_buffer_pool_read_requests : 페이지를 요청한 총 횟수
--   Innodb_buffer_pool_reads         : 그중 버퍼 풀에 없어서 디스크까지 간 횟수
-- 누적값이므로 쿼리 전후로 두 번 찍어 차이를 본다.

SHOW STATUS LIKE 'Innodb_buffer_pool_read%';

EXPLAIN ANALYZE
SELECT * FROM orders
WHERE member_id = 1 AND order_status = '배송완료';

SHOW STATUS LIKE 'Innodb_buffer_pool_read%';

-- 커버링 쿼리로 같은 측정
SHOW STATUS LIKE 'Innodb_buffer_pool_read%';

EXPLAIN ANALYZE
SELECT order_id, member_id, order_status FROM orders
WHERE member_id = 1 AND order_status = '배송완료';

SHOW STATUS LIKE 'Innodb_buffer_pool_read%';


-- 8) 인덱스의 비용 확인

-- stat_name = 'size' 는 그 인덱스가 차지한 페이지 수다.
-- 페이지 하나가 16KB이므로 * 16 / 1024 로 MB로 환산한다.
SELECT
    index_name,
    stat_value AS pages,
    ROUND(stat_value * 16 / 1024, 1) AS size_mb
FROM mysql.innodb_index_stats
WHERE database_name = 'dba_portfolio_perf'
  AND table_name    = 'orders'
  AND stat_name     = 'size';

-- 참고 : 이 인덱스는 삭제할 수 없다

-- 현재 orders 의 FK(member_id)를 받치는 인덱스가 이것뿐이므로
-- 아래 문장은 Error 1553 으로 거부된다.
--   Cannot drop index 'idx_orders_member_status':
--   needed in a foreign key constraint
--
-- DROP INDEX idx_orders_member_status ON orders;

-- 9) 선두 컬럼 규칙 검증

-- 복합 인덱스 (member_id, order_status) 가 있는 상태에서
-- 후행 컬럼인 order_status 만 조건으로 주면 인덱스를 쓸 수 있는가?
--
-- 측정값으로 '취소'(20,000건, 전체의 1%)를 사용한다.
-- 인덱스를 쓰지 못하는 원인은 두 가지가 가능하다.
--   1. 구조   - 선두 컬럼이 아니라서 구간을 집을 수 없다
--   2. 선택도 - 조건에 맞는 행이 너무 많아 옵티마이저가 거부한다
-- '취소'는 선택도(1%)가 가장 좋은 값이므로 2번이 배제된다.
-- 그런데도 인덱스를 쓰지 못하면 원인은 1번이다.
-- '배송완료'(70%)로 측정하면 두 원인이 동시에 성립해 구분할 수 없다.

-- 9-1. 선두 컬럼만 조건으로 사용 (대조군)

EXPLAIN
SELECT * FROM orders WHERE member_id = 1;

-- 9-2. 후행 컬럼만 조건으로 사용 + 전체 컬럼 조회

-- 인덱스를 훑어도 전체 컬럼이 필요해 테이블에 다시 접근해야 한다.
-- 북마크 룩업 20,000번은 테이블 페이지의 약 93%를 건드리므로
-- 테이블을 순차로 읽는 것이 더 싸다.

EXPLAIN
SELECT * FROM orders WHERE order_status = '취소';


-- 9-3. 후행 컬럼만 조건으로 사용 + 커버링

-- 조건은 9-2 와 같고 SELECT 목록만 다르다.
-- 인덱스만으로 답이 되므로 테이블에 가지 않는다.
-- 인덱스(75.7MB)가 테이블(115.7MB)보다 작아 인덱스를 훑는 쪽을 고른다.
-- 단 type=index 는 전체를 훑는 것이므로 좁힌 것은 아니다. rows 를 함께 봐야 한다.

EXPLAIN
SELECT order_status FROM orders WHERE order_status = '취소';

-- 10) 전체 스캔 시간 측정

-- 접근 단계와 처리 단계의 비용을 분리해 본다.
-- actual time 은 자식 노드의 시간을 포함한 누적값이므로
-- Filter 자기 몫 = Filter 의 값 - 자식 노드의 값 으로 구한다.

-- 각각 2회 실행한다.
EXPLAIN ANALYZE
SELECT * FROM orders WHERE order_status = '취소';

EXPLAIN ANALYZE
SELECT order_status FROM orders WHERE order_status = '취소';

-- 11) 전체 스캔의 디스크 읽기 확인

-- 읽는 양이 버퍼 풀(128MB)을 넘으면 적중률이 떨어진다.
-- 쿼리 전후로 찍어 차이를 본다.

SHOW STATUS LIKE 'Innodb_buffer_pool_read%';

EXPLAIN ANALYZE
SELECT * FROM orders WHERE order_status = '취소';

SHOW STATUS LIKE 'Innodb_buffer_pool_read%';

-- 커버링 쿼리로 같은 측정.
-- 같은 쿼리를 두 번 실행해도 디스크 읽기가 줄지 않는다.
-- 풀스캔으로 읽은 페이지는 버퍼 풀에 오래 남지 않는다.
SHOW STATUS LIKE 'Innodb_buffer_pool_read%';

EXPLAIN ANALYZE
SELECT order_status FROM orders WHERE order_status = '취소';

SHOW STATUS LIKE 'Innodb_buffer_pool_read%';

EXPLAIN ANALYZE
SELECT order_status FROM orders WHERE order_status = '취소';

SHOW STATUS LIKE 'Innodb_buffer_pool_read%';

-- 12) 컬럼 순서 - 등치 조건과 범위 조건을 섞는 경우

-- 대상 쿼리 : 특정 기간에 배송중인 주문 조회
--   order_status = '배송중'          등치 조건
--   order_date   7월 범위            범위 조건
--
-- 같은 두 컬럼으로 순서만 다른 인덱스 두 개를 만들어 비교한다.

-- 날짜 조건은 BETWEEN 대신 >= 와 < 로 쓴다.
-- order_date 가 DATETIME 이므로 BETWEEN '2025-07-01' AND '2025-07-31' 로 쓰면
-- 7월 31일의 00:00:00 만 포함되고 그날의 나머지 시간이 빠진다.

-- 12-0. 분포 확인

-- 데이터가 들어있는 날짜 범위
SELECT MIN(order_date), MAX(order_date) FROM orders;

-- 조건에 맞는 실제 건수 
SELECT COUNT(*) FROM orders
WHERE order_status = '배송중'
  AND order_date >= '2025-07-01' AND order_date < '2025-08-01';

-- 7월 전체 건수 
SELECT COUNT(*) FROM orders
WHERE order_date >= '2025-07-01' AND order_date < '2025-08-01';

-- 12-1. 인덱스 없는 상태 (baseline)
-- 조건이 두 개이고 둘 다 통계가 없으므로 filtered 가 기본값의 곱으로 나온다.
--   등치   1/10   = 10%
--   양쪽 범위 1/3 × 1/3 = 1/9 = 11.1%
--   곱하면 1.111%

EXPLAIN
SELECT order_id, member_id, order_date, total_price
FROM orders
WHERE order_status = '배송중'
  AND order_date >= '2025-07-01' AND order_date < '2025-08-01';

-- Filter 의 첫 행 시간이 크게 나오는데, 이는 조건에 맞는 데이터가
-- 테이블 후반부에 있다는 뜻이다 (날짜순 적재).

EXPLAIN ANALYZE
SELECT order_id, member_id, order_date, total_price
FROM orders
WHERE order_status = '배송중'
  AND order_date >= '2025-07-01' AND order_date < '2025-08-01';

-- 12-2. 잘못된 순서 : (범위 컬럼, 등치 컬럼)

CREATE INDEX idx_date_status ON orders(order_date, order_status);
ANALYZE TABLE orders;

SHOW INDEX FROM orders;

-- EXPLAIN ANALYZE 의 over (...) 부분을 본다.
-- order_status 가 등치가 아니라 하한(>=)으로만 쓰인다.
-- key_len 은 87 로 두 컬럼 바이트 합이지만, 실제로 좁힌 것은 날짜뿐이다.
-- Extra 의 Using index condition 은 ICP 로, 북마크 룩업 횟수를 줄인다.

EXPLAIN
SELECT order_id, member_id, order_date, total_price
FROM orders
WHERE order_status = '배송중'
  AND order_date >= '2025-07-01' AND order_date < '2025-08-01';

EXPLAIN ANALYZE
SELECT order_id, member_id, order_date, total_price
FROM orders
WHERE order_status = '배송중'
  AND order_date >= '2025-07-01' AND order_date < '2025-08-01';

-- 12-3. 올바른 순서 : (등치 컬럼, 범위 컬럼)

-- 둘 다 두면 옵티마이저가 어느 쪽을 고를지 섞이므로 기존 것을 지운다.
DROP INDEX idx_date_status ON orders;

CREATE INDEX idx_status_date ON orders(order_status, order_date);
ANALYZE TABLE orders;

SHOW INDEX FROM orders;

-- key_len 과 Extra 는 12-2 와 같지만 rows 와 filtered 가 다르다.
-- rows   168,756 → 24,410
-- filtered  10% → 100%   (읽은 것이 전부 결과. ICP 가 버릴 것이 없다)
EXPLAIN
SELECT order_id, member_id, order_date, total_price
FROM orders
WHERE order_status = '배송중'
  AND order_date >= '2025-07-01' AND order_date < '2025-08-01';

EXPLAIN ANALYZE
SELECT order_id, member_id, order_date, total_price
FROM orders
WHERE order_status = '배송중'
  AND order_date >= '2025-07-01' AND order_date < '2025-08-01';

-- 12-4. 인덱스 크기 확인

SELECT
    index_name,
    stat_value AS pages,
    ROUND(stat_value * 16 / 1024, 1) AS size_mb
FROM mysql.innodb_index_stats
WHERE database_name = 'dba_portfolio_perf'
  AND table_name    = 'orders'
  AND stat_name     = 'size';
