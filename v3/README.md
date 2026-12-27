# v3: QP 하나가 죽은 뒤에도 전송을 잇기 위한 라이브러리 수정 (진행 중)

v2는 QP 오류를 원인과 함께 전달하는 데서 끝남. v3는 그 뒤의 연구: 상대 프로세스와 다른 QP가 살아 있을 때 전송을 이어 가는 방법.
데이터를 고정 크기 블록으로 보내고, 블록마다 버전 워드를 같은 QP로 뒤이어 쓰고, 장애 뒤에는 도착하지 않은 블록만 여분 QP로 다시 보냄.
범위는 데이터 이동.

지금 이 폴더에 있는 것은 첫 단계: NVSHMEM v3.9.1-0에 대한 수정 세 개와 그 시험. 블록 계층과 NCCL 쪽은 아직 없음.

## 파일

| 경로 | 내용 |
|---|---|
| `patches/A.diff` | 핸들 하나를 넘긴 `nvshmemx_qp_quiet`가 그 QP를 기다리게 함. 2개 파일 +2 -3 |
| `patches/B1.diff` | 실패한 RC QP를 quiet가 오류로 반환(기본 QP 경로). 5개 파일 +27 -16 |
| `patches/B2.diff` | `nvshmemx_qp_quiet`, `_warp`, `_block`의 반환형을 void에서 int로. 3개 파일 +37 -31 |
| `s1/qpq.cu`, `s1/run.sh`, `s1/sum_q.py` | quiet 시험: 큰 put 뒤의 quiet(A), 오류 상태의 유지(P), 기본 QP 경로(D), 밀린 작업이 없는 quiet의 비용(E), 주입한 QP 오류(R) |
| `s1/e5_resend.cu`, `s1/run_e5.sh`, `s1/run_all.sh`, `s1/topup.sh`, `s1/summarize.py` | 블록 64개를 보내다 QP를 죽이고 도착하지 않은 블록만 여분 QP로 다시 보내는 시험. 실패는 quiet의 반환값으로 감지 |
| `gpu5/e5_resend.cu` | 같은 시험의 수정 전 형태(quiet에 핸들을 두 번 넘김). 원본 라이브러리와의 비교용 |
| `s1/build.sh`, `s1/build_e5.sh`, `s1/build_dbg.sh` | 시험 프로그램 빌드, debug device 라이브러리 빌드 |
| `s1/qres/` | quiet 시험의 실행별 원본 결과 |
| `s1/summary.txt` | 재전송 시험의 구성별 요약(통과 수, 감지 수, 시간의 중앙값과 범위). 실행마다 한 줄인 원본(`s1/results/`)은 이 저장소의 원시 데이터 규칙에 따라 넣지 않음 |

패치는 순서대로 적용. B2는 B1이 있어야 함. 시험한 조합은 A, A+B1, A+B1+B2.

```
git clone https://github.com/NVIDIA/nvshmem && cd nvshmem && git checkout v3.9.1-0
git apply ../patches/A.diff ../patches/B1.diff ../patches/B2.diff
```

새 함수, 타입, 매크로, 구조체 멤버는 없음. 더한 이름은 지역 변수 `status` 세 개와 include 한 줄.

## 고친 것

| 수정 | 고치기 전 | 고친 뒤 |
|---|---|---|
| A | `NVSHMEMX_QP_DEFAULT`의 값이 1이라 `nvshmemx_qp_quiet(pe, &h, 1)`이 `num_qps == 1` 조건에 걸려 기본 QP만 기다리고 돌아옴 | 핸들이 있으면 핸들로, 없으면 `num_qps`로 판단 |
| B1 | QP가 실패해도 quiet가 성공을 반환. debug 빌드는 assert로 정지 | quiet한 RC QP의 CQE를 읽어 오류면 `NVSHMEMX_ERROR_INTERNAL`을 반환. debug 빌드도 정지하지 않고 반환 |
| B2 | QP별 quiet가 void | 같은 상태를 호출자에게 반환. warp와 block은 한 thread라도 오류를 봤으면 오류 |

B1이 CQE를 한 번 더 읽는 이유: 기존 polling 함수는 밀린 작업이 없으면 오류 확인 전에 돌아오므로, 그 반환값으로는 이미 죽은 QP를 알 수 없음.

## 측정

환경: 장비 한 대, GPU 한 장에 PE 2개, P2P를 꺼서 NIC(IBGDA, RC QP)로 전송. release 빌드.

| 항목 | 결과 | 원본 결과 |
|---|---|---|
| A: 64 MiB put 뒤 QP별 quiet | 고치기 전 quiet 8.2에서 10.2 us, 직후 읽은 끝 워드가 새 값인 경우 0/30. 고친 뒤 13.10에서 13.11 ms, 30/30 | `s1/qres/A-391.txt`, `A-A.txt` |
| B1: 기본 QP에 잘못된 put을 보낸 뒤 quiet와 flush | 고치기 전 성공 반환 774/774(3회 실행). 고친 뒤 오류 반환 1290/1290(5회 실행), 같은 커널의 정상 QP는 성공 5/5 | `s1/qres/D-*.txt` |
| 오류 상태의 유지 | 한 번 실패한 QP의 quiet는 그 뒤에도 계속 오류: 3250/3250(다시 호출, thread 64개, warp, block, 새 put 뒤, 100 ms 뒤, 다음 커널). 정상 QP와 기본 QP는 성공 2600/2600 | `s1/qres/P-B2.txt` |
| 재전송 시험 | 28개 구성 각 30회, 840회 모두 끝까지 일치. 실패 감지 720/720. 장애 없는 실행의 오류 반환 0/120, 재전송 뒤 여분 QP의 오류 반환 0/720 | `s1/summary.txt`의 `q-*`. 오류 반환 수 두 개는 실행별 원본에서 집계 |
| 장애 없는 전송 시간 | 64 KiB 블록 64개 790 us 대 790 us, 1 MiB 블록 64개 12176 us 대 12173 us(원본 대 수정본, 30회 중앙값) | `s1/summary.txt`의 `391-*`, `bu-*` |
| 밀린 작업이 없는 quiet | `nvshmem_quiet` 12.28 us에서 15.00 us, network quiet 8.76 us에서 10.35 us, QP 하나 6.54 us에서 8.00 us(10000번씩 5회 실행의 중앙값). RC QP 하나에 약 0.7 us | `s1/qres/E-*.txt` |
| 상대가 응답하지 않는 장애 | 상대 프로세스의 QP를 오류 상태로 바꾸면 보내는 쪽 quiet가 3.54에서 3.79 s 뒤에 오류를 반환(7회). `NVSHMEM_IB_TIMEOUT`을 14에서 12로 낮춰도 같음. 원인 미확인 | `s1/qres/R-retry-*.txt` |
| 자기 QP가 오류 상태가 된 장애 | quiet가 0.4에서 0.5 ms 뒤에 오류를 반환(3회) | `s1/qres/R-local-B2.txt` |

재전송 시험의 구성: 장애 없음(N), 실패를 감지해 버전 워드를 읽고 빠진 블록만 재전송(F), 버전 워드를 읽지 않고 전부 재전송(W). 죽이는 위치는 블록 1, 32, 63개를 보낸 뒤. 블록 크기 64 KiB와 1 MiB. 받는 쪽 reader가 버전이 맞는 블록만 받아들이며 전체를 검사하는 구성(chk)과 시간만 재는 구성(time).

## 한계

- DCI의 오류는 반환하지 않음. DC 모드에서는 상태를 얻을 수 없음.
- `nvshmem_quiet`, 자동 경로, fence는 여전히 상태를 버림.
- `NVSHMEM_TIMEOUT_DEVICE_POLLING`을 켠 빌드에서 polling timeout은 오류로 반환되지 않음(기본은 꺼짐).
- 실패한 QP로 하는 blocking get은 release 빌드에서 조용히 돌아오고 받는 버퍼를 그대로 둠. 원본도 같음. 여분 QP로 읽은 값은 그 QP의 quiet 상태를 본 뒤에만 믿을 수 있음.
- gdaki 경로의 A는 컴파일하지 않음(GPUNETIO 꺼짐). nvshmem4py 바인딩은 다시 생성하지 않음.
- 장애는 원격 접근 오류(heap 밖 주소로 put)와 주입한 QP 오류로만 만듦. 링크를 내리는 시험은 하지 않음.

## 실행

스크립트의 가정: `~/rdma-recovery/block-unit/` 아래에 `nvshmem/`(패치 적용본과 그 빌드), `s1/`, `gpu5/`, 그리고 `~/rdma-recovery/base391/nvshmem`(원본 빌드), `~/rdma-recovery/env.sh`, `~/rdma-recovery/repro/libqperr.so`(v2의 `repro/qperr.c`). 다른 환경에서는 경로 변경 필요.

```
cd ~/rdma-recovery/block-unit/s1
./build.sh B2 && ./build_e5.sh
./run.sh qpq_B2 P-B2 P            # 오류 상태의 유지
./run_all.sh && ./topup.sh        # 재전송 시험 전체
python3 summarize.py results > summary.txt
```
