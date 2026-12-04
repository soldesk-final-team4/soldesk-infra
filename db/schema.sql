/*
# 역할 : 테이블 및 계정 생성
# 실행위치 : RDS MySQL
*/

/****************************************
*******   soldining_app 계정 생성   *******
*****************************************/
USE soldining;

CREATE USER IF NOT EXISTS 'soldining_app'@'%'
IDENTIFIED BY 'YOUR_STRONG_PASSWORD'
REQUIRE SSL;

GRANT SELECT, INSERT, UPDATE, DELETE
ON soldining.*
TO 'soldining_app'@'%';

SHOW GRANTS FOR 'soldining_app'@'%';

SHOW TABLES;



/****************************************
**********   Database 생성   **********
*****************************************/
CREATE DATABASE IF NOT EXISTS soldining
    DEFAULT CHARACTER SET utf8mb4
    DEFAULT COLLATE utf8mb4_unicode_ci;

USE soldining;




/****************************************
*********   식당 테이블 생성   *********
*****************************************/
CREATE TABLE IF NOT EXISTS restaurants (
    id              BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    owner_sub       VARCHAR(255)    NOT NULL,
    name            VARCHAR(100)    NOT NULL,
    region          VARCHAR(100)    NOT NULL,
    category        VARCHAR(50)     NOT NULL,
    description     TEXT,
    address         VARCHAR(255)    NOT NULL,

    PRIMARY KEY (id),

    INDEX idx_restaurants_owner_sub (owner_sub),
    INDEX idx_restaurants_name (name),
    INDEX idx_restaurants_region (region),
    INDEX idx_restaurants_category (category)

) ENGINE = InnoDB
  DEFAULT CHARSET = utf8mb4
  COLLATE = utf8mb4_unicode_ci
  COMMENT = '승인된 식당 정보';



/****************************************
*********   식당 테이블 COMMENT   *******
*****************************************/
ALTER TABLE restaurants
    MODIFY COLUMN id
        BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '식당 고유 ID',
    MODIFY COLUMN owner_sub
        VARCHAR(255) NOT NULL COMMENT 'Cognito 식당 사업자 고유 ID',
    MODIFY COLUMN name
        VARCHAR(100) NOT NULL COMMENT '식당명',
    MODIFY COLUMN region
        VARCHAR(100) NOT NULL COMMENT '식당 소재 지역',
    MODIFY COLUMN category
        VARCHAR(50) NOT NULL COMMENT '음식 카테고리',
    MODIFY COLUMN description
        TEXT COMMENT '식당 소개 및 상세 설명',
    MODIFY COLUMN address
        VARCHAR(255) NOT NULL COMMENT '식당 상세 주소';







/****************************************
*********   메뉴 테이블 생성   *********
*****************************************/
CREATE TABLE IF NOT EXISTS menus (
    id              BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    restaurant_id   BIGINT UNSIGNED NOT NULL,
    name            VARCHAR(100)    NOT NULL,
    price           DECIMAL(12,2)   NOT NULL,
    description     TEXT,
    image_key       VARCHAR(1024),

    PRIMARY KEY (id),

    INDEX idx_menus_restaurant_id (restaurant_id),

    CONSTRAINT fk_menus_restaurant
        FOREIGN KEY (restaurant_id)
        REFERENCES restaurants (id)

) ENGINE = InnoDB
  DEFAULT CHARSET = utf8mb4
  COLLATE = utf8mb4_unicode_ci
  COMMENT = '식당별 음식 및 가격 정보';



/****************************************
*********   메뉴 테이블 COMMENT   *******
*****************************************/
ALTER TABLE menus
    MODIFY COLUMN id
        BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '메뉴 고유 ID',
    MODIFY COLUMN restaurant_id
        BIGINT UNSIGNED NOT NULL COMMENT '식당 고유 ID (FK)',
    MODIFY COLUMN name
        VARCHAR(100) NOT NULL COMMENT '메뉴명',
    MODIFY COLUMN price
        DECIMAL(12,2) NOT NULL COMMENT '메뉴 판매 가격',
    MODIFY COLUMN description
        TEXT COMMENT '메뉴 상세 설명',
    MODIFY COLUMN image_key
        VARCHAR(1024) COMMENT 'AWS S3 메뉴 이미지 객체 Key';







/****************************************
*********   예약 테이블 생성   *********
*****************************************/
CREATE TABLE IF NOT EXISTS reservations (
    id              BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    member_sub      VARCHAR(255)    NOT NULL,
    restaurant_id   BIGINT UNSIGNED NOT NULL,
    menu_id         BIGINT UNSIGNED NOT NULL,
    visit_date      DATE            NOT NULL,
    visit_time      TIME            NOT NULL,
    guests          INT UNSIGNED    NOT NULL,
    unit_price      DECIMAL(12,2)   NOT NULL,
    status          VARCHAR(20)     NOT NULL DEFAULT 'PENDING',
    created_at      DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,

    PRIMARY KEY (id),

    INDEX idx_reservations_member_sub (member_sub),
    INDEX idx_reservations_restaurant_id (restaurant_id),
    INDEX idx_reservations_menu_id (menu_id),
    INDEX idx_reservations_visit_date (visit_date),
    INDEX idx_reservations_status (status),

    CONSTRAINT fk_reservations_restaurant
        FOREIGN KEY (restaurant_id)
        REFERENCES restaurants (id),

    CONSTRAINT fk_reservations_menu
        FOREIGN KEY (menu_id)
        REFERENCES menus (id)

) ENGINE = InnoDB
  DEFAULT CHARSET = utf8mb4
  COLLATE = utf8mb4_unicode_ci
  COMMENT = '사용자 식당 예약 정보';




/****************************************
*********   예약 테이블 COMMENT   *******
*****************************************/
ALTER TABLE reservations
    MODIFY COLUMN id
        BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '예약 고유 ID',
    MODIFY COLUMN member_sub
        VARCHAR(255) NOT NULL COMMENT 'Cognito 일반 회원 고유 ID',
    MODIFY COLUMN restaurant_id
        BIGINT UNSIGNED NOT NULL COMMENT '예약 대상 식당 고유 ID (FK)',
    MODIFY COLUMN menu_id
        BIGINT UNSIGNED NOT NULL COMMENT '예약 대상 메뉴 고유 ID (FK)',
    MODIFY COLUMN visit_date
        DATE NOT NULL COMMENT '식당 방문 예정 일자',
    MODIFY COLUMN visit_time
        TIME NOT NULL COMMENT '식당 방문 예정 시간',
    MODIFY COLUMN guests
        INT UNSIGNED NOT NULL COMMENT '예약 방문 인원수',
    MODIFY COLUMN unit_price
        DECIMAL(12,2) NOT NULL COMMENT '예약 신청 당시 메뉴 단가',
    MODIFY COLUMN status
        VARCHAR(20) NOT NULL DEFAULT 'PENDING'
        COMMENT '예약 상태 (PENDING: 대기, APPROVED: 승인, CANCELLED: 취소)',
    MODIFY COLUMN created_at
        DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '예약 신청 일시';











/*********************************************************
*********   식당등록 신청정보 테이블 생성   *********
*********************************************************/
CREATE TABLE IF NOT EXISTS restaurant_requests (
    id              BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    owner_sub       VARCHAR(255)    NOT NULL,
    submission_key  VARCHAR(255)    NOT NULL,
    payload         JSON            NOT NULL,
    status          VARCHAR(20)     NOT NULL DEFAULT 'PENDING',
    reason          TEXT,
    restaurant_id   BIGINT UNSIGNED DEFAULT NULL,
    created_at      DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
    reviewed_at     DATETIME        DEFAULT NULL,
    reviewed_by     VARCHAR(255)    DEFAULT NULL,

    PRIMARY KEY (id),

    UNIQUE KEY uk_requests_submission_key (submission_key),

    INDEX idx_requests_owner_sub (owner_sub),
    INDEX idx_requests_status (status),
    INDEX idx_requests_restaurant_id (restaurant_id),

    CONSTRAINT fk_requests_restaurant
        FOREIGN KEY (restaurant_id)
        REFERENCES restaurants (id)

) ENGINE = InnoDB
  DEFAULT CHARSET = utf8mb4
  COLLATE = utf8mb4_unicode_ci
  COMMENT = '식당 등록 신청 및 관리자 승인 정보';




/*********************************************************
*********   식당등록 신청정보 테이블 COMMENT   ***********
*********************************************************/
ALTER TABLE restaurant_requests
    MODIFY COLUMN id
        BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '식당 등록 신청 고유 ID',
    MODIFY COLUMN owner_sub
        VARCHAR(255) NOT NULL COMMENT 'Cognito 식당 사업자 고유 ID',
    MODIFY COLUMN submission_key
        VARCHAR(255) NOT NULL COMMENT '중복 등록 방지용 신청 식별자',
    MODIFY COLUMN payload
        JSON NOT NULL COMMENT '식당 및 메뉴 등록 신청 상세 정보 (JSON)',
    MODIFY COLUMN status
        VARCHAR(20) NOT NULL DEFAULT 'PENDING'
        COMMENT '신청 상태 (PENDING: 대기, APPROVED: 승인, REJECTED: 반려)',
    MODIFY COLUMN reason
        TEXT COMMENT '식당 등록 신청 반려 사유',
    MODIFY COLUMN restaurant_id
        BIGINT UNSIGNED DEFAULT NULL COMMENT '승인 후 생성된 식당 고유 ID (FK)',
    MODIFY COLUMN created_at
        DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '식당 등록 신청 일시',
    MODIFY COLUMN reviewed_at
        DATETIME DEFAULT NULL COMMENT '관리자 승인 또는 반려 처리 일시',
    MODIFY COLUMN reviewed_by
        VARCHAR(255) DEFAULT NULL COMMENT 'Cognito 승인 또는 반려 처리 관리자 고유 ID';
