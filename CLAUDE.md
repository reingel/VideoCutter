# VideoCutter

## 개요
본 앱은 오래된 비디오 영상 파일을 불러와 원테이크로 촬영된 부분들로 잘라서 저장하는 프로그램이다.

## 기능
- macOS 앱이다.
- Open 버튼을 클릭하면 파일선택 창이 뜬다.
- 비디오 파일(.mp4, .asf)을 선택하면 열어서 화면에 썸네일을 보여준다.
- 썸네일은 첫 스틸화면이다.
- 아래 타임라인 영역에서는 영상의 시간 순 스틸사진을 보여준다.
- Cut 버튼을 누르면 원테이크로 촬영된 구간을 분리하는 세로 선들을 표시한다.
- Save 버트을 누르면 각 구간을 원래 파일명에 숫자를 붙여 순차적으로 원본 옆 원본 이름의 폴더에 저장한다(`이름/이름_01.mp4` … `이름_10.mp4`, `이름_11.mp4`, 100개 이상이면 세 자리).
- 저장포맷을 .mp4이다.
- 분할 정보(경계, 저장/버림, 감도, 커서 위치, 마지막 저장 파일 이름)는 영상 옆 `<파일 이름>.videocutter.json`에 자동 저장되고, 다시 열면 그대로 불러온다(다시 나누기용). 손으로 고친 경계가 있으면 Cut이 덮어쓰기 전에 묻는다.
- 타임라인 확대는 1×~4× 정수 단계다(`ProjectModel.zoom`; 상태 표시줄 −/+·슬라이더, ⇧ + / ⇧ − 키, 타임라인 위 ⌘ + 휠·핀치). 1×는 영상 전체가 화면 안 줄(최대 5줄)에 들어가는 개관, 4×는 짧은 구간까지 번호가 들어가는 줄 수(개관의 4배 이상)이고 그 사이는 기하급수로 늘어난다.
- 타임라인이 스크롤되면 재생 커서가 있는 줄을 가운데 줄로 애니메이션 스크롤한다(정지 중에는 줄이 바뀔 때마다, 재생 중에는 새 구간이 시작될 때만; 여러 줄에 걸친 구간을 재생하는 동안은 움직이지 않는다).
- 재생 모드: 연속 재생(경계선 무시), 구간 재생(경계선을 만나면 다음 구간 첫 프레임에서 정지, 반복 아님). M 또는 1/2 키로 바꾸고, 선택은 UserDefaults `segmentMode`에 남는다.
- 장면 사이의 단색 화면·노이즈 구간은 잘라서 버린다(저장 안 함). 구간 번호 클릭 또는 X 키로 저장/버림을 바꿀 수 있다.

## 개발
- SwiftPM + SwiftUI(macOS 15+), Xcode 없이 Command Line Tools로 빌드한다. 미디어 처리는 Homebrew `ffmpeg`/`ffprobe` CLI를 호출한다.
- 빌드: `swift build` / 앱 번들: `scripts/build_app.sh` → `VideoCutter.app`
- 앱 아이콘: `swift scripts/make_icon.swift`로 `Resources/AppIcon.icns`(+미리보기 `AppIcon.png`)를 다시 그린다. 빌드 스크립트가 번들에 복사한다.
- 파이프라인 점검(GUI 없이): `.build/debug/VideoCutter --selftest <영상> <출력폴더>`
- 파일을 연 채로 실행: `VIDEOCUTTER_OPEN=<영상> ./VideoCutter.app/Contents/MacOS/VideoCutter` (`VIDEOCUTTER_CUT=1`을 더하면 Cut까지 자동 실행, `VIDEOCUTTER_ZOOM=3`으로 타임라인 확대 배율 지정)
- 단색/노이즈 판정 기준값은 `FrameStat.isSolid`/`isNoise`([SceneAnalyzer.swift](Sources/VideoCutter/SceneAnalyzer.swift))에 있다.
- macOS 27 SDK의 `@State`는 Xcode 전용 매크로라서 CLT에서 빌드되지 않는다. 대신 `@ViewState`(typealias)를 쓴다.
- 분할 정보 파일은 [SidecarStore.swift](Sources/VideoCutter/SidecarStore.swift). 편집 후 0.5초 뒤에 쓰고, 다른 파일을 열거나 창을 닫거나 종료할 때 바로 쓴다.
- 저장 인코딩은 libx264 CRF 18이고, `-maxrate`로 원본 전체 비트레이트의 85%를 넘지 않게 한다(오디오 AAC 128k). 예전처럼 고정 비트레이트(원본×2, 최소 4M)로 하면 오래된 저비트레이트 파일이 몇 배로 커진다. h264_videotoolbox는 libx264가 없을 때만 쓴다.
- NSEvent 로컬 모니터에서는 그 이벤트 종류에 있는 속성만 읽는다. 예를 들어 휠 이벤트에서 `magnification`을 읽으면 예외가 나고 AppKit이 그 이벤트를 버려서 휠 스크롤이 통째로 동작하지 않는다.
- 타임라인 행은 `LazyVStack`으로 그리고, 행 안에서는 그 행의 구간만 다룬다(`ProjectModel.bounds`/`fileLabels` 캐시, `segments(in:_:)` 이진 탐색). 행 그리기 코드에서 전체 구간·전체 프레임을 훑지 않는다. 마우스 호버 위치는 `HoverPoint`에 따로 두어 호버 선만 다시 그린다.
- 재인코딩할 때는 `MediaService.exactTimestamps`(`-fps_mode passthrough` 등)를 반드시 붙인다. 빠뜨리면 .asf의 ms 단위 타임스탬프가 1/fps 격자로 맞춰지면서 경계가 1프레임 어긋난다.
