# SwiftMCP 설계와 공식 SDK 비교

2026-12-28 기준. [공식 등급표](https://modelcontextprotocol.io/docs/2026-07-28/sdk)의 Tier 1 일곱 구현을 비교했다. 이 저장소는 axiom-orient의 별도 구현이다. 공식 Swift SDK의 등급은 이 저장소에 적용되지 않는다.

## 지원 범위

[현행 명세](https://modelcontextprotocol.io/specification/2026-07-28)와 [변경 목록](https://modelcontextprotocol.io/specification/2026-07-28/changelog)을 기준으로 MCP 2026-07-28만 지원한다. 2025-11-25 이전 계열의 초기화, 버전 하향, 프로토콜 세션과 전용 Xcode 브리지 제품은 제공하지 않는다. 기존 Xcode 소비자는 새 버전에서 해당 제품을 찾을 수 없다. 과거 관찰 기록은 당시 버전에만 적용한다.

| 결정 | 구현과 관찰할 조건 |
| --- | --- |
| [버전](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning) | MCPProtocolVersion은 단일 값을 허용한다. MCPRequestMetadata가 매 요청에서 버전과 기능을 요구한다. 서버는 server/discover를 제공하고 미지원 버전에 -32022와 지원 목록을 보낸다. 상대가 여러 버전을 광고해도 현재 버전만 선택한다. |
| [전송](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports) | stdio는 줄 단위 프레임과 취소 통지를 사용한다. HTTP는 POST 응답의 JSON 또는 요청별 SSE를 사용한다. MCPHTTPServerHandler가 본문과 표준 헤더를 대조한다. 연결 종료로 이미 시작된 변경의 롤백을 추정하지 않는다. |
| 입력과 구독 | [MRTR](MRTR.md)은 input_required와 불투명 requestState로 다음 요청을 구성한다. subscriptions/listen은 구독별 통지와 취소를 처리한다. roots, sampling, 요청별 logging은 현행 명세에 폐기 예정으로 남아 있다. 새 선언은 이를 켜지 않는다. 독립 역방향 RPC, logging/setLevel과 자원별 구독은 등록할 수 없다. |
| [도구](https://modelcontextprotocol.io/specification/2026-07-28/server/tools) | 각 요청의 권한에 따라 목록과 실행을 다시 판단한다. 이름순, private TTL 0, 엄격한 입력 검사, 구조화 결과와 같은 JSON의 텍스트를 사용한다. readOnlyHint는 권한을 주지 않는다. 선언 어댑터는 단일 페이지와 단일 실행을 제공한다. 여러 라운드는 MCPServerBuilder.registerOutcome에서 처리한다. |
| [인증](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization) | HTTPAuthorizationProvider와 verifier가 토큰과 인증 경계를 담당한다. OAuth 발견, 발급, 갱신과 대화형 로그인은 앱 또는 외부 인증 제공자가 맡는다. 전체 OAuth 적합성은 확인되지 않았다. |
| 확장 | [Tasks](MCPTasks.md)는 별도 제품이다. 일반 호출이 Tasks 지원을 암시하지 않는다. WebMCP와 Apple App Intents는 별도 플랫폼 API다. |

## Tier 1 구현과 선택 근거

| 구현과 원문 | 확인한 구조 | 이 SDK의 선택 |
| --- | --- | --- |
| [TypeScript v2](https://ts.sdk.modelcontextprotocol.io/v2/migration/support-2026-07-28) | 현대 요청의 메타데이터와 상태 재전송을 처리하고 구형 연결 경로도 제공한다. | 버전 하향을 제외하고 요청 단위 검증과 도구 변환을 분리한다. |
| [Python v2](https://py.sdk.modelcontextprotocol.io/whats-new/) | 타입 계약과 실행기를 분리하고 프로세스 내부 호출도 제공한다. | 선언은 MCPTool을 만들고 로컬 앱과 서버가 같은 함수를 호출한다. |
| [Go](https://go.sdk.modelcontextprotocol.io/protocol/) | 초기화 방식과 무상태 방식, 스트림과 취소를 구분한다. | 단일 버전으로 전송한다. 연결이 끊겨도 변경 요청을 자동 재전송하지 않는다. |
| [C# v2](https://csharp.sdk.modelcontextprotocol.io/v2/concepts/stateless/stateless.html) | 공유 서버의 요청별 격리와 세션 정책을 분리한다. | 주체와 작업 공간은 인증된 호스트가 결정한다. 프로세스 전역 승인 상태를 두지 않는다. |
| [Rust](https://github.com/modelcontextprotocol/rust-sdk/blob/main/README.md) | 도구 매크로, 라우터, 별도 전송 계층을 제공한다. | 매크로는 타입과 함수 연결만 생성한다. 서버 등록은 명시적으로 한다. |
| [Ruby](https://github.com/modelcontextprotocol/ruby-sdk/blob/main/ROADMAP.md) | 구버전 공존과 현행 기능의 폐기 계획을 설명한다. | 요청 범위에 맞춰 이전 핸드셰이크를 제거한다. |
| [공식 Swift SDK](https://github.com/modelcontextprotocol/swift-sdk/blob/main/docs/server.md) | 타입이 있는 도구 결과와 호출 문맥, 서버 수명을 제공한다. | Swift 6의 Sendable 값, actor, MainActor를 적용한다. 선언에서 Apple 프레임워크를 직접 요구하지 않는다. |

## 경계와 실패 처리

- MCP는 JSON, 스키마, 요청, 응답, 클라이언트와 서버 실행을 맡는다. 선언, SwiftUI, AppIntents, SwiftSyntax를 import하지 않는다.
- MCPDeclarationMacros는 빌드 호스트에서만 실행한다. MCPDeclarations는 스키마, 검증과 호출을 제공한다. MCPControls와 MCPAppIntents는 서로 독립적으로 선택한다. SwiftSyntax 의존성은 패키지 해석에 나타날 수 있다.
- MCPDeclaredTools는 중복 ID를 거절한다. 로컬 목록은 읽기 전용 가용성 검사만 최대 8개씩 병렬 처리하고 이름순으로 돌려준다. 서버의 visible과 authorize는 요청별로 실행한다. 등록 실패 시 원래 builder를 유지한다.
- MCPCommandLedger는 서버의 변경 승인 후 동작 진입 전에 ID를 한 번 확보한다. 호스트가 승인된 주체, 작업 공간과 논리적 명령에 결속한 키를 제공한다. 요청 번호나 모델의 문자열만으로 결속하지 않는다. 중복과 용량 초과는 거절한다. 실패와 취소 후에도 예약을 유지한다. 기본 4096개 한도는 설치한 원장마다 적용된다. 여러 서버나 재시작을 넘는 보장은 수신 저장소의 트랜잭션과 고유 키가 필요하다.
- 로컬 호출의 승인은 호출자가 소유한다. Runo 소비자는 기존 Agent 승인과 효과 원장을 사용한다. 앱은 실행 직전 대상, 권한, 판본을 동일한 격리 범위에서 확인하고 저장 결과를 재조회한다. UI의 활성화 확인은 실제 업무 저장을 보장하지 않는다.

## 실행과 목록의 일관성

- [서버](../Sources/MCP/Runtime/MCPServer.swift)는 준비한 요청을 소유한 서버에서 한 번만 실행한다. 복사본도 같은 실행 권한을 공유한다. 새 요청을 따로 준비한 경우에는 논리적 명령의 중복을 원장이 막는다.
- 취소에 사유가 없어도 실행 작업을 직접 취소한다. 비동기 도구 조회가 끝나면 취소를 다시 확인한다. 호출을 이미 시작했다면 호스트가 실제 결과를 확인해야 한다.
- [클라이언트](../Sources/MCP/Runtime/MCPClient.swift)는 호출자가 취소된 경우에도 전송 취소 작업의 종료를 기다린다. 호스트가 전송 연결과 자원 종료를 담당한다.
- [HTTP 수신부](../Sources/MCPHTTPClient/MCPHTTPClient.swift)는 프레임만 전달한다. MCPClient가 응답 ID, 종료 프레임, 도구 이름과 스키마를 확인한 뒤 허용한 도구의 헤더 매핑을 반영한다. 캐시에서 읽은 목록에도 같은 규칙을 적용한다. 직접 open만 호출하면 목록을 자동 등록하지 않는다.
- tools/list_changed 및 invalidateCache의 tools, all, 해당 endpoint는 입력 검증과 HTTP 헤더 매핑을 함께 비운다. 이전 세대의 목록으로 덮어쓰지 않는다. 인증 주체가 바뀌면 클라이언트와 전송 객체를 함께 교체한다.

## 검증 한계

[공식 적합성 도구](https://github.com/modelcontextprotocol/conformance)의 0.2.0에서 2026-07-28 고정 목록은 필수 시나리오 69개를 제시했다. 로컬 서버에서 server-stateless, tools-list, dns-rebinding-protection 및 별도 보류 시나리오 http-header-validation을 실행했다. HTTP 검사기는 첫 도구를 빈 인자로 호출한다. 필수 text를 가진 echo를 첫 도구로 썼을 때 -32602를 관찰했다. 인자가 없는 about을 등록하고 목록을 이름순으로 정렬한 뒤 네 시나리오가 통과했다. 프롬프트 변경 알림은 미지원으로 건너뛰었다. 전체 점수, 실서비스 인증, 모든 전송, 실제 Siri 또는 모든 화면의 성능을 뜻하지 않는다.

MCPStdioShared는 줄 단위 입출력, 자원 한도와 파이프 종료만 공개한다. 호스트별 메시지 의미와 실행 권한은 소유하지 않는다.
