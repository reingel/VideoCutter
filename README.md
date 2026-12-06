<p align="center"><img src="Resources/AppIcon.png" width="128" alt="VideoCutter 아이콘"></p>

# VideoCutter

오래된 비디오 파일(.mp4, .asf)을 원테이크로 촬영된 구간별로 잘라 각각 .mp4로 저장하는 macOS 앱이다.
장면 전환 지점을 자동으로 찾고, 장면 사이의 단색 화면·노이즈 구간은 버린다.

## 요구 사항

- macOS 15 이상
- [Homebrew](https://brew.sh) `ffmpeg` (`ffprobe` 포함): `brew install ffmpeg`
- 빌드: Xcode Command Line Tools (Xcode는 필요 없다)

## 빌드와 실행

```bash
./scripts/build_app.sh      # → VideoCutter.app
open VideoCutter.app
```

## 사용법

1. **Open** (⌘O): 비디오 파일을 연다. 창에 끌어다 놓아도 된다. 첫 화면이 썸네일로 표시되고, 아래 타임라인에 시간 순 스틸 사진이 나온다.
2. **Cut** (⌘K): 원테이크 구간을 분석해 경계에 세로선을 긋는다. 단색·노이즈 구간은 "버림"으로 표시된다.
   - 결과가 마음에 들지 않으면 왼쪽 패널의 **감도** 슬라이더를 조정하고 다시 Cut 한다.
3. 경계를 확인하고 고친다. 스페이스로 재생하면서 경계 앞뒤를 프레임 단위로 볼 수 있다.
4. **Save** (⌘S): 버리지 않은 구간을 원본과 같은 폴더에 `원본이름_1.mp4`, `원본이름_2.mp4` … 로 저장한다.
   - 저장할 때는 항상 재인코딩(H.264 + AAC)하므로 프레임 단위로 정확하게 잘린다.
   - 인터레이스 영상은 디인터레이스해서 저장한다.

### 단축키

| 분류 | 키 | 동작 |
|---|---|---|
| 파일 | ⌘O / ⌘K / ⌘S | 열기 / 구간 분석 / 구간별 저장 |
| 재생 · 커서 | Space | 재생 / 정지 |
| | 드래그 | 커서 이동 |
| | ← / → | 커서 1프레임 이동 |
| | ⌘ + ← / → | 커서 1초 이동 |
| | ⇧ + ← / → | 이전 / 다음 경계로 |
| 경계선 | 클릭(선) | 경계선 선택 |
| | ⌥ + 드래그 | 경계선을 1프레임 단위로 이동 |
| | ⌥ + ← / → | 선택한 경계선 1프레임 이동 |
| | C / 더블클릭 | 커서 위치 / 클릭한 위치에 경계 추가 |
| | Delete | 선택한 경계 삭제 |
| 구간 | 번호 클릭 / X | 그 구간 / 커서가 있는 구간의 저장·버림 전환 |

오른쪽 아래 **타임라인 확대** 슬라이더로 타임라인을 여러 줄로 펼쳐 볼 수 있다.

## 동작 방식

- 미디어 처리는 모두 `ffmpeg`/`ffprobe` CLI로 한다.
- 장면 전환은 ffmpeg의 `scdet` 필터로 찾는다.
- 단색·노이즈 판정에는 축소한 회색조 프레임마다 잰 다음 값을 쓴다.
  - 공간 표준편차
  - 이웃 화소 차이
  - 이전 프레임과의 차이
- AVPlayer가 열지 못하는 .asf 같은 파일은 재생용 저해상도 프록시를 만든다.
  - 프록시는 `~/Library/Caches/VideoCutter/`에 캐시된다.

## 개발

```bash
swift build
.build/debug/VideoCutter --selftest <영상> <출력폴더>   # GUI 없이 분석·저장 점검
VIDEOCUTTER_OPEN=<영상> VIDEOCUTTER_CUT=1 ./VideoCutter.app/Contents/MacOS/VideoCutter
swift scripts/make_icon.swift                            # 앱 아이콘 다시 그리기
```

| 파일 | 내용 |
|---|---|
| `Sources/VideoCutter/MediaService.swift` | probe, 프레임 추출, 분석, 내보내기, 재생 프록시 |
| `Sources/VideoCutter/SceneAnalyzer.swift` | 단색·노이즈 판정, 경계 목록 생성 |
| `Sources/VideoCutter/ProjectModel.swift` | 앱 상태와 편집 동작 |
| `Sources/VideoCutter/TimelineView.swift` | 멀티라인 타임라인, 경계선·커서 편집 |
| `Sources/VideoCutter/PlaybackController.swift` | AVPlayer 재생, seek, 프레임 스텝 |
| `Sources/VideoCutter/ContentView.swift` | 창 레이아웃, 왼쪽 패널, 키보드 처리 |
| `Sources/VideoCutter/FFmpeg.swift` | ffmpeg/ffprobe 실행 래퍼 |

개발 시 주의할 점은 [CLAUDE.md](CLAUDE.md)의 "개발" 항목에 정리되어 있다.
