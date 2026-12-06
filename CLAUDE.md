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
- Save 버트을 누르면 각 구간을 원래 파일명에 숫자를 붙여 순차적으로 저장한다.
- 저장포맷을 .mp4이다.
- 장면 사이의 단색 화면·노이즈 구간은 잘라서 버린다(저장 안 함). 구간 번호 클릭 또는 X 키로 저장/버림을 바꿀 수 있다.

## 개발
- SwiftPM + SwiftUI(macOS 15+), Xcode 없이 Command Line Tools로 빌드한다. 미디어 처리는 Homebrew `ffmpeg`/`ffprobe` CLI를 호출한다.
- 빌드: `swift build` / 앱 번들: `scripts/build_app.sh` → `VideoCutter.app`
- 앱 아이콘: `swift scripts/make_icon.swift`로 `Resources/AppIcon.icns`(+미리보기 `AppIcon.png`)를 다시 그린다. 빌드 스크립트가 번들에 복사한다.
- 파이프라인 점검(GUI 없이): `.build/debug/VideoCutter --selftest <영상> <출력폴더>`
- 파일을 연 채로 실행: `VIDEOCUTTER_OPEN=<영상> ./VideoCutter.app/Contents/MacOS/VideoCutter` (`VIDEOCUTTER_CUT=1`을 더하면 Cut까지 자동 실행, `VIDEOCUTTER_ZOOM=3`으로 타임라인 확대 배율 지정)
- 단색/노이즈 판정 기준값은 `FrameStat.isSolid`/`isNoise`([SceneAnalyzer.swift](Sources/VideoCutter/SceneAnalyzer.swift))에 있다.
- macOS 27 SDK의 `@State`는 Xcode 전용 매크로라서 CLT에서 빌드되지 않는다. 대신 `@ViewState`(typealias)를 쓴다.
- 재인코딩할 때는 `MediaService.exactTimestamps`(`-fps_mode passthrough` 등)를 반드시 붙인다. 빠뜨리면 .asf의 ms 단위 타임스탬프가 1/fps 격자로 맞춰지면서 경계가 1프레임 어긋난다.
