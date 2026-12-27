# RDMA 장애 특성화와 복구

[English](README.md)

RDMA 통신에서 장애가 났을 때 그 정보가 NIC에서 application까지 어디서 남고 어디서 사라지는지에 대한 측정.
남은 정보로 원인을 얼마나 구분할 수 있는지, 언제 application을 고치지 않고 안전하게 복구할 수 있는지에 대한 확인.
대상은 CPU verbs, NCCL, 그리고 GPU가 직접 통신을 시작하는 GPU-initiated RDMA 스택(NVIDIA NCCL GIN, NVSHMEM IBGDA).

GPU-initiated 스택에서는 GPU 커널이 NIC에 직접 요청을 올리므로, 실패한 요청의 오류가 application에 닿지 않고 조용히 멈추거나
틀린 값으로 끝나는 경우가 생김. 이 저장소는 그 지점을 찾아 측정하고, 라이브러리 안에서 고치는 작업의 기록.

## 요약

- **NVIDIA 라이브러리 문제 네 건 발견과 보고.** NVSHMEM의 CPU 프록시가 doorbell record 주소를 잘못 계산해 장애 뒤 application이
  멈추는 문제([NVIDIA/nvshmem#117](https://github.com/NVIDIA/nvshmem/issues/117), NVIDIA가 release 3.9.1에서 수정), release 빌드가 오류
  완료를 버리는 문제([#120](https://github.com/NVIDIA/nvshmem/issues/120)), NCCL GIN에서 실패한 put이 device 코드에 보이지 않는
  문제([NVIDIA/nccl#2483](https://github.com/NVIDIA/nccl/issues/2483)), 지원하지 않는 설정값을 받아 멈추는
  문제([#2480](https://github.com/NVIDIA/nccl/issues/2480)).
- **장애 전파 규칙 다섯 가지 정리.** 장애 정보가 계층을 올라가며 사라지는 양상을 측정하고, 결과를 보기 전에 세운 예측으로 검증.
- **네 건 모두 release 소스에서 수정.** 실패한 요청이 반환값, 조회, host 경고를 통해 원인과 함께 application에 전달.
- **원인 보존.** 뒤따른 flush가 CQE의 원인을 덮어써도, NIC가 QP context에 보관하는 첫 오류를 읽어 원인 복원.
- **오류 분류의 근거 재정립.** 드라이버가 정의한 CQE syndrome 13개 중 10개 재현, 두 라이브러리가 실제로 낼 수 있는 6개만 분류에 포함.
- **상대 죽음의 조기 판정(NCCL GIN).** 죽은 rank에게 보내던 ring 이웃의 host 오류 스레드가 약 0.5 s에 판정(원본은 약 58 s 정지). 오판 0회.
- **다른 감지 방법과의 비교.** 상대의 죽음을 아는 시간: PyTorch의 NCCL heartbeat 감시 480 s(기본값), NCCL 기본 약 58 s,
  elastic 학습의 heartbeat 15 s(기본값, 별도 통신 필요), `NCCL_IB_TIMEOUT` 축소 3.5 s(일시 장애도 오류가 됨), 이 작업 약 0.5 s.
  별도 제어 통신 없이, GPU 경로에 코드를 더하지 않고, 오판 없이 판정.
- **작은 정상 경로 비용.** 원본 대비 NCCL +0.1–0.9%, NVSHMEM +1–2%.
- **투명 복구는 설계와 측정 뒤 중단.** 실패한 QP를 다시 세워 떠 있던 요청을 이어 보내는 방식을 두 장비 사이 860회로 측정.
  막히는 곳: QP를 두 방향이 같이 씀, 메시지의 첫 PSN을 알 수 없어 여러 패킷 write의 29%가 메시지 중간에서 다시 시작(오류 없는
  데이터 손상), 응답 쪽을 다시 세운 뒤의 atomic은 끝나지 않음. 고칠 수 있는 고장의 몫도 작음(공개된 운영 연구에서 스위치·케이블이
  작업 중단의 8.4%로 상한, 대부분은 죽음 판정이 다루는 프로세스·GPU·장비 고장). 장애 뒤의 길은 원인과 함께 오류 반환 → shrink →
  그 step 재실행. 별도 통로로 양쪽이 합의해 다시 세우는 방식은 만들지 않고 향후 연구로 남김.
- **작업은 여기서 마무리(2026-11).** 중심은 세분화된 진단과 빠른 죽음 판정.

## 연구 질문

1. 장애가 나면 NIC, 완료 기록(CQE), 라이브러리, API, 호스트 중 어디까지 오류가 전달되는가
2. 남은 정보로 장애 원인을 몇 가지로 구분할 수 있는가
3. 어떤 장애를 application 수정 없이, 데이터를 잃거나 중복하지 않고 복구할 수 있는가

## 저장소 구성

| 폴더 | 내용 |
|---|---|
| [`v3/`](v3) | 진행 중인 후속 연구(2026-12). QP별 quiet가 그 QP를 기다리고 실패한 QP를 상태로 반환하게 하는 NVSHMEM v3.9.1-0 패치와 시험 |
| [`v2/`](v2) | 현재 작업. NCCL v2.32.6-1과 NVSHMEM v3.8.0-0의 release 소스에 대한 패치, 재현 프로그램, 측정 기록 |
| [`v1/`](v1) | 1차 작업의 기록(2026-09 – 2026-11-18). 장애 전파 측정, 사전 등록 실험 24건, 원시 데이터 목록 |

## 주요 결과

### v2: 오류 전달과 상대 죽음의 판정 (2026-11)

| 주제 | 결과 | 위치 |
|---|---|---|
| 오류 전달 | 고치기 전: GIN은 실패한 put 뒤의 대기가 끝나지 않고, NVSHMEM은 실패한 쓰기를 성공처럼 반환. 고친 뒤: NCCL 재현 120회에서 멈춤 0회, 실패가 `ncclRemoteError`로 전달. NVSHMEM은 원인을 출력하고 중단(기본)하거나 `nvshmemx_get_op_error()`로 조회 | `v2/patches/`, `v2/repro/` |
| 원인 보존 | CQ 칸이 하나뿐인 구성에서 스레드 8개·64개로 장애를 넣으면 CQE에는 flush만 남음. QP context 조회로 매번 원인(`0x13/0x88`, `0x12/0x8a`) 복원 | `v2/RECORD.md` 6절 |
| 오류 분류 | 전체 집합은 드라이버 정의 13개. 소프트웨어로 10개 재현, 3개는 재현 불가 사유 기록. write·read·atomic만 쓰는 GPU 경로에 해당하는 것은 6개 | `v2/RECORD.md` 4절 |
| 같은 코드, 다른 원인 | 잘못된 rkey·범위 밖·권한 없음이 모두 `0x13/0x88`, 상대 QP 파괴·오류·초기화가 모두 `0x15/0x81`. 상대의 생사는 오류 코드로 구분 불가 | `v2/repro/synd.c` |
| host 오류 스레드 | NCCL GIN에서 application이 묻지 않아도 QP 오류를 원인과 함께 경고로 출력. 장애 없는 실행 한 번에 스레드당 CPU 약 89 us(51–129 us; 1 s마다 포트 카운터를 읽음) | `v2/RECORD.md` 4.3절 |
| 상대 죽음의 판정 | host 오류 스레드가 포트 카운터 `rp_cnp_handled`의 상승, ring 이웃 소켓의 닫힘, ACK를 못 받은 PSN(QUERY_QP)으로 판정하고 그 rank로 가는 QP만 오류로 전환. rank 4개에서 받는 rank를 전송 도중 죽이면 보내던 rank만 판정, flush 정지 0.49–0.72 s(8회, 원본은 약 58 s 정지). 장애 없는 실행·상대가 살아 있는 QP 오류·이웃의 정상 종료(카운터 잡음 포함)에서 오판 0회. 오류가 기록된 communicator도 `ncclCommShrink(NCCL_SHRINK_ABORT)`는 수락 | `v2/RECORD.md` 4.2절, 6절 |
| counter 대기 해제 | counter 값만 보는 `waitCounter`가 QP 오류나 죽음 판정에도 끝나지 않던 것(제한 시간이 없으면 멈춤)을 device context의 `failed` 바이트로 해제(abort flag처럼 폴링 10000번에 한 번 읽음). 돌던 대기가 죽은 뒤 약 0.5 s에 끝남(대기 시작 기준 538–565 ms, 8회). 대기 비용: 제한 시간 없음 +0.2%(대기당 약 20 ns), 제한 시간 있음 차이 없음 | `v2/RECORD.md` 4.2절, 6절 |
| 강제 shrink의 범위 | `NCCL_SHRINK_ABORT` 예외는 초기화가 성공으로 끝난 communicator에만 적용. 초기화 실패 뒤의 강제 shrink: 고치기 전 `ncclSuccess`와 NULL communicator(2/2), 고친 뒤 `ncclRemoteError`(2/2) | `v2/RECORD.md` 4.2절, 6절 |
| 다른 감지 방법과의 비교 | 상대의 죽음을 아는 시간과 조건을 다섯 방법으로 비교(아래 표). 두 값은 소스의 기본값, 나머지는 측정 | `v2/RECORD.md` 4.2절 |
| 정상 경로 비용 | 원본 대비 NCCL `ring_exchange` 구성 4가지 +0.1–0.9%(20회씩 두 번, 원본의 회차 간 편차 0.1–3.5%, 예제의 device 코드는 counter 대기 수정 전후가 같음). NVSHMEM put 지연 +1.1%, p 지연 +1.7%(10회) | `v2/RECORD.md` 6절 |

**다른 감지 방법과의 비교.** 기본값 둘은 소스에서 읽은 값(PyTorch v2.6.0의 heartbeat 감시 480 s, TorchElastic의 keep-alive
5 s × 3회)이고 이 장비에서 잰 값이 아님. 나머지는 이 저장소의 측정. 출처는 `v2/RECORD.md` 4.2절.

| 방법 | 상대의 죽음을 아는 시간 | 추가 통신 | 한계 |
|---|---|---|---|
| PyTorch의 NCCL heartbeat 감시 | 480 s(기본값) | 없음 | 멈춤만 감지하고 원인은 모름 |
| NCCL 기본(재시도 초과) | 약 58 s | 없음 | 죽음과 경로 장애를 구분 못 함 |
| elastic 학습의 heartbeat(TorchElastic) | 15 s(기본값) | 필요 | 별도 통신과 agent 필요, worker 전체 재시작 |
| `NCCL_IB_TIMEOUT` 축소(14) | 3.5–3.8 s | 없음 | 그보다 긴 일시 장애도 오류가 됨(추론) |
| 이 작업 | 약 0.5 s | 없음 | 오판 0회 |

### v1: 장애 전파 측정 (2026-09 – 2026-11)

| 주제 | 결과 | 위치 |
|---|---|---|
| 정보가 사라지는 지점 | 장애 정보는 위 계층으로 갈수록 감소. GIN은 대기 API에서 장애가 정상과 구분되지 않고, NVSHMEM은 실패한 쓰기를 성공처럼 반환 | `v1/harness/gpu-initiated/propagation/` |
| 살아 있는 상대 | 상대가 살아 있어도 QP가 요청을 받을 수 없으면 죽었을 때와 같은 오류. 탐지기가 살아 있는 상대를 죽었다고 오판하기 시작하는 정지 시간을 사전 예측 | `v1/harness/live_peer/` |
| 완료 계약 | 오류 상태의 NIC는 doorbell record 값까지만 완료를 생성. NVSHMEM #117과 여러 스택의 동작을 설명하는 규칙 | `v1/harness/gpu-initiated/completion_contract/` |
| 감지 시간 | 재전송이 끝나 오류가 보이기까지 IB 타임아웃 14에서 3.5–3.8 s, 기본값 20에서 약 58 s. 이 시간을 미리 계산하는 모델 | `v1/harness/ack_timeout/` |
| 종료 순서 | 상대 프로세스가 죽는 순서에 따라 같은 장애가 다른 오류 코드로 보고 | `v1/harness/teardown_order/` |
| 실제 application | 공식 예제는 완료를 확인하는 호출 밖의 장애를 보지 못해 정지. 장애 일정을 봉인한 blind test로 판정 | `v1/harness/blind/` |
| 호출 밖 감지 | 감지를 application 호출 밖으로 옮긴 뒤의 감지 중앙값 18.6 ms, 상대가 죽은 경우 0.11 s 안에 오류로 종료 | `v1/harness/gpu-detect/` |

1차 작업의 복구 구현(패치와 설계 문서)은 저장소에서 내렸고, 그 전 커밋과 태그에 보존. 남은 문서의 틀리거나 낡은 대목은
[`v1/ERRATA.md`](v1/ERRATA.md).

## 작업 방식

- **사전 등록(v1):** 2026-10-06부터 실험마다 가설, 예측, 판정 기준, 반복 수를 측정 전에 고정하고 Git 태그(`prereg/...`)와 해시로 기록.
  사전 등록 실험 24건, 모두 종료. 등록 뒤 바뀐 것은 실험 폴더의 `DEVIATIONS.md`에 날짜와 이유 기록
- **Blind test(v1):** 장애 일정을 무작위로 정해 봉인하고, 정답을 모르는 판정자가 판정을 먼저 커밋한 뒤 개봉
- **검증:** v1은 고정한 판정식을 그대로 적용하는 스크립트로 채점, 채점 코드를 보지 않는 독립 재집계와 코드 리뷰. 틀린 예측도 그대로 보고. v2는 단계마다 독립 코드 검사
- **데이터:** 원시 로그는 GitHub Release(`data-...`), 체크섬은 [`v1/DATA.md`](v1/DATA.md)
- **표시:** v2 기록은 서술마다 `[측정]`, `[추론]`, `[미확인]`을 구분

## 범위와 한계

- **장비:** 노드 한 쌍과 NIC 한 종류(ConnectX-6). mlx5 기반 스택으로 범위 한정
- **장애 종류:** 소프트웨어로 주입한 장애. 케이블이나 펌웨어 결함 같은 물리 장애는 미포함
- **vendor_err:** 드라이버 헤더에 정의가 없어 측정으로 정한 값. 펌웨어 20.43.4100 한 가지에서 측정
- **GPU:** 워크스테이션용 GPU 두 장(Quadro RTX 5000, RTX A4000). NCCL의 rank 4개 구성과 NVSHMEM은 GPU 한 장에 프로세스 둘
- **죽음 판정:** 전송 도중 죽은 rank를 그 rank에게 보내던 ring 이웃이 판정. counter 대기(`waitCounter`)도 판정과 QP 오류로 풀림
  (돌던 대기가 죽은 뒤 약 0.5 s에 끝남(대기 시작 기준 538–565 ms, 8회); 고치기 전은 멈춤). host 오류 스레드가 없는 구성(completion
  channel 없음, SDK 방식)은 application이 `ncclCommGetAsyncError`를 불러야 풀림(코드로 판단). signal 대기(`waitSignal`)는
  그대로(자기 제한 시간으로만 끝남, 돌려 보지 않음). 스위치가 있는 망의 실제 혼잡에서는 미확인
- **복구:** 투명 복구는 만들지 않음(근거와 측정은 `v2/RECORD.md` 4.3절). 죽은 rank의 교체는 step 재실행 위에서 가능(shrink
  12–66 ms(중앙값 약 20 ms), grow 328–335 ms; 죽음 → shrink → grow를 한 실행에서 이어서도 확인, application 상태 복사는 미확인).
  같은 번호로 끼워 넣는 제자리 교체는 범위 밖. 장애는 모두 소프트웨어로 주입(실제 경로 고장은 재시도가 끝난 뒤, 약 47 s 뒤에야 `0x15`).
  별도 통로로 양쪽이 합의해 QP를 함께 다시 세우는 방식은 한쪽 재구성의 막힘 둘을 풀 수 있으나(추론, 미측정) 향후 연구
- **비교의 기본값:** PyTorch와 TorchElastic의 감지 시간은 소스에서 읽은 기본값이고 이 장비에서 재지 않음
- **초기 연구:** `v1/experiments/`와 `v1/docs/`는 다른 클러스터에서 한 것이고, 일부 수치는 현재 환경에서 재측정하지 않음

## 실험 환경

| 노드 | NIC | GPU |
|---|---|---|
| rain | ConnectX-6, fw 20.43.4100 | Quadro RTX 5000 (sm_75) |
| sunny | ConnectX-6, fw 20.43.4100 | RTX A4000 (sm_86) |

100 GbE RoCE v2 직결. 문서와 스크립트의 주소는 문서용 예시 값.

## 라이선스

[MIT](LICENSE). 단, NCCL과 NVSHMEM에 대한 패치(`*.diff`)와 그 안의 원래 코드는 각 프로젝트의 라이선스.
