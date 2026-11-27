# NUT-XX bolt11_hold POC 계획 (해커톤)

Nov 27, 2026

## 목표

regtest에서 Electrum 사용자가 온체인 BTC를 보내고 Cashu ecash를 받는다. mint는 [NUT-XX](NUT-XX-Pay-met-bolt11-hold-invoice.md) `bolt11_hold`로 스왑 서버의 HTLC를 잡고, 공개된 preimage로 settle한다.

- **보여줄 것:** NUT-XX 스펙, CDK 레퍼런스 구현, Electrum 스왑 서버와의 E2E 스왑
- **범위 밖:** holdD, LND 기반 SwapD, nostr 전송, NUT-17, 수수료 모델, mainnet

## 소프트웨어 구성

| 구성 요소 | 선택 | 역할 |
| --- | --- | --- |
| 스펙 | NUT-XX (`docs/`) | 프로토콜 정의 |
| 체인 | bitcoind regtest | 공용 체인 |
| 인덱서 | ElectrumX | Electrum 사용자와 스왑 서버용. Electrum `tests/regtest/run_electrumx.sh` 재사용 |
| Mint | CDK `cdk-mintd` fork + LND hold processor | NUT-XX 구현 |
| Mint LN | LND | `invoicesrpc` hold invoice |
| 스왑 서버 | Electrum `swapserver` 플러그인, 수정 없음 | H 발급, LN 결제, 온체인 claim |
| 사용자 | Electrum 라이브러리 스크립트 + CDK 지갑 CLI | 스왑 진행, quote, settle, 발행 |

Esplora는 쓰지 않는다. CDK는 체인을 보지 않고 LND는 bitcoind에 직접 붙는다.

### 토폴로지

```
bitcoind ── ElectrumX ──┬── Electrum 사용자 (온체인 지갑, LN 없음)
   │                    └── Electrum swapserver (자체 LN 노드)
   │                              │  채널: swapserver → mint LND
   └────────── LND (mint) ◀───────┘
                  │ gRPC invoicesrpc
            cdk-payment-processor (LND hold)  ◀─ gRPC ─  cdk-mintd
```

swapserver가 mint LND로 채널을 열어 mint의 inbound 유동성을 만든다.

## Electrum normal swap과의 대응

Electrum의 현재 normal swap 흐름(`electrum/submarine_swaps.py` `normal_swap` docstring)에서 사용자의 hold invoice 역할을 mint가 맡는다. 스왑 서버는 바꾸지 않는다.

| # | Electrum 흐름 | POC에서 |
| --- | --- | --- |
| 1 | `createnormalswap`: 서버가 preimage 생성, H 전달 | 그대로 |
| 2 | 사용자가 H로 hold invoice를 만들어 `addswapinvoice` | mint quote 생성 → mint 인보이스를 전달 |
| 3 | 서버가 HTLC 전송, 사용자가 잡음 | mint quote가 `HELD` |
| 4 | 사용자가 funding tx broadcast | `settle_deadline` 검증 후 broadcast |
| 5 | 서버가 온체인 claim, preimage 공개 | 그대로 |
| 6 | 사용자가 HTLC fulfill | claim tx에서 preimage 추출 → `/settle` |
| 7 | | NUT-20 서명으로 발행 |

### 시간 조건

| 항목 | 값 | 근거 |
| --- | --- | --- |
| 인보이스 `min_final_cltv` | 432 | 서버 허용 상한 435 (`MAX_MIN_FINAL_CLTV_DELTA`) |
| 온체인 lockup 기한 | 현재 + 60~100 | `MIN_LOCKTIME_DELTA`, `MAX_LOCKTIME_DELTA` |
| `settle_margin_blocks` | 22 | mint 설정. LND `invoices.holdexpirydelta`(v0.21.8 기본 18)보다 커야 함 |
| `settle_deadline` | 약 현재 + 410 | 최소 HTLC 만료 높이 − margin |

사용자는 `settle_deadline > lockup 기한 + 여유`일 때만 4단계로 간다. Electrum의 안전 조건 `onchain_locktime < LN_locktime`과 같다.

## 새로 만들 것

### 1. `cdk-lnd-hold` payment processor (Rust)

`cdk-payment-processor` gRPC 서버로 구현한다.

| RPC | 동작 |
| --- | --- |
| `GetSettings` | `bolt11_hold` custom method, CLTV 범위, `settle_margin_blocks`, `max_pending_quotes` |
| `CreatePayment` | `extra_json`의 `payment_hash`, `min_final_cltv_expiry_delta` 검증 → `AddHoldInvoice` |
| `CheckIncomingPayment` | `LookupInvoice`로 상태와 HTLC `expiry_height` 반환 |
| `WaitPaymentEvent` | `SETTLED` 후에만 결제 이벤트 전송 |
| `SettleIncoming` (신규) | preimage 검증, 저장, `SettleInvoice`, 재시도 |

- `SubscribeSingleInvoice`로 `ACCEPTED`를 감지해 `hold_state`와 `settle_deadline`을 갱신한다.
- 블록 높이가 `settle_deadline`을 넘으면 `CancelInvoice` 후 `CANCELLED`.
- preimage와 hold 상태는 processor 자체 SQLite에 저장한다.

### 2. CDK fork 패치

| 항목 | 위치 |
| --- | --- |
| `POST /v1/mint/quote/{method}/{quote_id}/settle` 라우트 | `cdk-axum/src/custom_router.rs` |
| `SettleIncoming` RPC 추가 | `cdk-payment-processor/src/proto/payment_processor.proto` |
| 조회 시 `extra` 갱신 | `cdk/src/mint/issue/mod.rs` (생성 시 한 번만 저장됨) |
| hold 인보이스에 대한 내부 정산 거부 | `cdk/src/mint/melt/mod.rs` |
| `payment_hash` 유일 제약 | mint quote와 melt quote 전체 |
| `SETTLED`면 만료 후에도 발행 허용 | 발행 경로 |

### 3. 사용자 스왑 클라이언트

- **Electrum 쪽 (Python):** Electrum을 라이브러리로 사용한다. `createnormalswap` → quote 생성 → `addswapinvoice` → HELD 폴링과 deadline 검증 → `create_funding_tx`로 broadcast → claim 감시와 `extract_preimage` → `/settle`.
- **Cashu 쪽 (Rust CLI):** CDK 지갑 기반. `quote <H> <amount>`, `settle <quote> <preimage>`, `mint <quote>`. Python에서 subprocess로 호출한다.
- `cdk-ffi` Python 바인딩은 custom method `extra` 지원이 확인되면 대안으로 쓴다.

## 마일스톤

### M0. 환경

- [x] Electrum `tests/regtest/regtest.sh swapserver_success_forward` 통과
- [x] regtest 스크립트에 LND 추가, bitcoind 공유
- [x] swapserver → LND 채널 개설, swapserver가 LND 인보이스를 결제
- [x] LND hold invoice를 swapserver가 결제할 때 ACCEPTED와 HTLC 개수 확인 (MPP)

**완료 기준:** swapserver가 LND의 hold invoice를 결제하고, `lncli settleinvoice`로 정산된다.

### M1. Mint

- [x] `cdk-lnd-hold` processor: quote 생성, HELD 감지, settle, cancel
- [x] CDK fork 패치 6개
- [x] mintd 설정으로 `bolt11_hold` 노출

**완료 기준:** curl로 quote 생성 → 다른 노드에서 `payinvoice` → `HELD`와 `settle_deadline` → `/settle` → `SETTLED` → 발행. 에러 코드 20011~20016이 각 조건에서 나온다.

### M2. 스왑 E2E

- [x] Cashu CLI: quote, settle, mint
- [x] Electrum 스왑 스크립트
- [x] deadline 검증 실패 시 funding tx를 보내지 않는다

**완료 기준:** 사용자 스크립트 한 번 실행으로 온체인 BTC를 보내고 ecash를 받는다. regtest 스크립트에 테스트로 추가한다.

### M3. 데모 보강

- [x] watcher 사이드카: lockup 감시, preimage 추출, `/settle` 호출
- [x] 사용자 오프라인 시나리오: watcher가 settle, 사용자는 나중에 발행
- [x] deadline 초과 시나리오: mint가 cancel, quote `CANCELLED`
- [x] 데모 스크립트 (`scripts/demo.sh`)
- [ ] 발표 자료 (보류: 스크립트만 진행)

### M4. 워처 없이 mint가 settle (진행 중)

워처를 따로 두지 않고 mint가 직접 lockup을 감시해 settle한다. 사용자는 funding broadcast 직후 오프라인이 되어도 된다.

- [x] NUT-XX에 선택 기능 추가: quote 요청 `lockup.script`, settings `auto_settle_onchain`, 스크립트 검증 에러 코드
- [x] processor: quote 생성 시 스크립트가 `H`를 포함하는지 검증, LND ChainNotifier로 lockup 감시, claim tx에서 preimage 추출, 기존 settle 경로로 정산, 감시 상태 SQLite 저장과 재시작 복구
- [x] 스왑 클라이언트가 quote 요청에 `lockup`을 실어 보냄
- [x] regtest 시나리오: 워처 없이 사용자 오프라인, mint가 자동 settle, 사용자는 나중에 발행
- [x] 데모 장면 추가

설계 메모:
- 등록은 quote 생성 요청에 포함한다. 사용자는 `createnormalswap`으로 lockup 스크립트를 quote 생성 전에 받으므로 추가 호출이 없다. `/settle` 바디에 넣는 방식은 settle 의미가 섞여 쓰지 않는다.
- 새 신뢰는 거의 없다. 사용자는 이미 mint를 신뢰하고(수탁형), mint는 `sha256(P) == H`를 검사하며, 발행은 여전히 NUT-20 서명이 필요하다. mint에게 settle은 손익 중립이다.
- 외부 `/settle`은 유지한다. 자동 settle과 멱등으로 공존한다.
- submarine swap 전용 기능이다. preimage 보유자가 직접 `/settle`하는 에스크로에는 필요 없다.

### M5. 데모 TUI

regtest 데모를 Textual TUI로 보여준다. UI와 로직을 분리해 둘 다 헤드리스로 테스트한다.

- [ ] 이벤트 계층: 스왑 클라이언트가 단계별 JSONL 이벤트 출력 (`quote_created`, `held`, `funded`, `claimed`, `settled`, `minted`, 실패와 중단 포함). regtest E2E에서 이벤트 순서와 값 단언
- [ ] Textual TUI: 온체인 잔액, 진행 타임라인(HELD 시 deadline 대 locktime 강조), ecash 잔액, 시나리오 버튼
- [ ] 헤드리스 테스트: 녹화한 이벤트 파일로 `App.run_test()` + 스냅샷 테스트 (regtest 스택 불필요)
- [ ] 마무리 장면(선택): ecash 토큰을 cashu.me에서 수령. 브라우저에서 로컬 mint 접근과 CORS 확인 후 결정

## 먼저 확인할 위험

| 위험 | 확인 시점 | 실패 시 |
| --- | --- | --- |
| Electrum LN이 LND로 라우팅하지 못함 | M0 | 채널 직접 연결, 기능 비트 확인 |
| CDK에 `extra` 갱신 경로 없음 | M1 시작 | 조회 경로에서 processor 재조회 패치 |
| MPP로 HTLC가 여러 개 | M0 | 최소 `expiry_height` 사용, 전액 accept 시에만 HELD |
| 지불한 quote가 만료 후 발행 거부됨 | M1 | 발행 경로 패치 |
| swapserver가 mint 인보이스 형식을 거부 | M2 시작 | `_check_bolt11_invoice` 조건에 맞춰 인보이스 생성 |

## 작업 분할 (AGENTS 루프)

Writer 태스크는 하나씩, 테스트가 통과해야 리뷰로 넘긴다.

| 순서 | 태스크 | 의존 |
| --- | --- | --- |
| T1 | regtest 스크립트에 LND 추가, 채널 개설 | |
| T2 | M0 hold invoice 결제 확인 스크립트 | T1 |
| T3 | proto에 `SettleIncoming` 추가, 클라이언트·서버 코드 생성 | |
| T4 | processor: `CreatePayment`, `CheckIncomingPayment` | T3 |
| T5 | processor: ACCEPTED 감지, deadline 계산, cancel | T4 |
| T6 | processor: settle, preimage 저장, 재시도 | T4 |
| T7 | cdk-axum `/settle` 라우트, 에러 코드 | T3 |
| T8 | 조회 시 `extra` 갱신 | T4 |
| T9 | 내부 정산 거부, hash 유일 제약, 만료 후 발행 | |
| T10 | Cashu CLI | T7 |
| T11 | Electrum 스왑 스크립트 | T2, T10 |
| T12 | E2E regtest 테스트 | T11 |
| T13 | watcher 사이드카 | T12 |
| T13b | 키 없는 watch 파일, 여러 스왑 동시 감시 | T13 |
| T14 | 데모 스크립트 | T13b |
| T15a | NUT-XX lockup 자동 settle, processor 구현 | T14 |
| T15t | 테스트 스크립트 개선: 스택 재사용, 케이스 단위 실행, 진행 스트리밍 | T15a |
| T15b | 스왑 클라이언트 `lockup` 전송, regtest와 데모 | T15t |
| T15c | `max_pending_quotes` 적용, `/v1/info`에 custom method 옵션(`auto_settle_onchain` 등) 노출, 클라이언트가 `--mint-auto-settle` 전에 광고 확인 | T15a |
| T16 | 이벤트 계층 (JSONL) | T15b |
| T17 | Textual TUI와 헤드리스 테스트 | T16 |

## 미결

- [x] processor 저장소: CDK fork 안 `crates/cdk-lnd-hold`
- [x] Electrum 스왑 스크립트: 독립 스크립트 `contrib/bolt11_hold_swap/`
- [ ] NUT-XX를 `cashubtc/nuts`에 draft PR로 올릴 시점
- [ ] 발표 자료 (보류)

## 향후: 조기 취소 `/cancel` (보류)

현재 스펙에서는 아무도 취소를 요청할 수 없다. mint가 `settle_deadline`이 지나야 취소한다. 스왑에서는 문제가 없지만, "거래가 깨졌으니 지금 돌려줘야 하는" 경우가 흔한 용도에서는 지불자 돈이 최대 3~4일 묶인다.

제안:
- quote 생성 시 취소 권한 공개키를 묶는다(NUT-20과 같은 방식).
- `POST /v1/mint/quote/bolt11_hold/{quote_id}/cancel`에 그 키의 서명을 보내면, mint는 `HELD`인 HTLC를 즉시 취소하고 `CANCELLED`로 바꾼다.
- settle은 preimage로, cancel은 취소 키 서명으로 한다. preimage가 저장된 뒤에는 취소할 수 없다.

`bolt11_hold`는 지불자, preimage 보유자, 수령자(NUT-20 키)를 분리하므로, 판정자는 LN 노드 없이 hold invoice 기반 프로토콜을 운영할 수 있다.

| 유즈케이스 | 묶는 돈 | settle | cancel |
| --- | --- | --- | --- |
| Electrum submarine swap (이번 POC) | 스왑 서버의 LN 결제 | 온체인 claim으로 preimage 공개 | funding 전 사용자가 포기 |
| P2P 거래 에스크로 (Mostro, RoboSats) | 판매자의 판매 대금 | 판매자가 법정화폐 수령 확인 | 구매자 미송금, 거래 취소, 분쟁에서 판매자 승소 |
| 거래 보증금(본드) (RoboSats) | 메이커·테이커 보증금 | 위반 시 몰수 | 정상 완료 시 반환 (대부분) |
| 조건부 결제 (프리랜서, 마켓플레이스) | 구매 대금 | 납품 확인 | 납품 실패, 주문 취소 |
| 예약·디파짓 (숙소, 렌탈) | 보증금 | 파손 등으로 차감 | 문제없이 반납 |
| 베팅·예측시장 | 참가자 판돈 | 결과 확정 | 경기 무효, 오라클 실패 |

한계:
- 보류 기간 상한: CLTV 432~576이면 약 3~4일. 더 긴 분쟁이나 예약에는 맞지 않는다.
- 판정자 신뢰: preimage와 취소 키를 가진 쪽을 믿어야 한다. 원래 에스크로 구조와 같다.
