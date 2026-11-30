# Phone Plus · 한국어 안내

[중국어 메인 README](README.md) · [문제 해결](docs/TROUBLESHOOTING.md) · [개발 계획](docs/PLAN.md)

Phone Plus는 Android 무선 디버깅을 다시 연결하고 [scrcpy](https://github.com/Genymobile/scrcpy)로 화면을 미러링하는 macOS 메뉴 막대 앱입니다. Apple Silicon을 우선 지원합니다. Android 11부터 제공되는 무선 디버깅 기능이 필요합니다. Android 버전별 실기기 검증 현황은 [검증 기준](docs/BASELINE.md)을 참고하세요.

1. [릴리스](https://github.com/0xlic/phone-plus/releases)에 빌드가 있다면 내려받거나, Xcode 명령줄 도구를 설치한 뒤 저장소에서 `./mac/build_app.sh`를 실행합니다.
2. `Phone Plus.app`을 열어 설치 마법사로 `/Applications`에 설치합니다. macOS가 요청하면 로컬 네트워크 접근을 허용합니다.
3. Mac과 휴대폰을 같은 Wi‑Fi에 연결합니다. 휴대폰의 **설정 → 개발자 옵션 → 무선 디버깅**에서 페어링 코드를 표시한 뒤, 앱의 페어링 코드 버튼을 눌러 휴대폰에 표시된 IP 주소, 포트와 6자리 코드를 입력합니다(권장). 또는 앱에 기본으로 표시되는 QR을 스캔할 수 있습니다.
4. 화면을 미러링하려면 scrcpy를 설치한 뒤 메뉴 막대에서 **화면 미러링 시작하기**를 선택하거나 `⌘M`을 누릅니다. scrcpy가 없으면 Homebrew로 `brew install scrcpy`를 실행할 수 있습니다.

기존 무선 연결 및 미러링 기능을 유지합니다. 선택한 Android 앱만 macOS 앱 아이콘으로 수동 등록하는 미리 보기는 [메인 README의 안내](README.md#手动添加-android-应用图标)를 참고하세요. 앱 목록을 자동으로 검색하지 않으며 관리 화면은 아직 없습니다. 새 고화질 프로필은 아직 준비되지 않았고 앱 내 업데이트는 잠시 비활성화되어 있습니다. 충돌을 피하려면 원본 앱이나 다른 버전의 ADB 서버를 시작하는 도구와 함께 실행하지 마세요.

이 프로젝트는 [Wireless ADB Reconnect](https://github.com/da-itda/wireless-adb-reconnect)를 기반으로 하며 원본 저작권 표시와 [MIT 라이선스](LICENSE)를 유지합니다.
