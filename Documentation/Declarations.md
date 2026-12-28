# 앱 동작 선언

Swift 6.4, iOS 16 이상 또는 macOS 13 이상에서 사용한다. 서비스에는 MCPDeclarations, SwiftUI에는 MCPControls, 기존 App Intent에는 MCPAppIntents 제품을 선택한다.

~~~swift
import MCPDeclarations

@MCPEntity
struct Note: Codable {
  let text: String
  let revision: Int
}

@MCPEntry
actor Notes {
  private var note = Note(text: "before", revision: 1)
  private func canSave() -> Bool { note.revision < 2 }

  @MCPAction(.readOnly, description: "Read the note.")
  func read() -> Note { note }

  @MCPAction(.mutation, description: "Save the reviewed edit.", availableWhen: "canSave")
  func save(text: String, revision: Int) throws -> Note {
    guard canSave(), revision == note.revision else { throw MCPDeclarationError.unavailable }
    note = Note(text: text, revision: revision + 1)
    return note
  }
}
~~~

서비스 인스턴스는 앱이 유지한다. mcpDeclarations()는 전체 선언, mcpActions()는 지금 가능한 동작을 반환한다. availableWhen은 부작용 없는 Bool 함수다. 변경 메서드 안에서 실제 저장과 판본 비교를 함께 처리한다. Swift 매크로는 같은 타입 본문의 선언을 읽는다. 데이터 타입은 저장 프로퍼티와 Codable 키가 같은 값만 노출한다. 선택값은 생략할 수 있다. 명시적 null과 nil 이외의 기본 인자는 지원하지 않는다.

~~~swift
let store = Notes()
let catalog = try await MCPDeclaredTools(sources: [store])
var builder = try MCPServerBuilder(implementation: MCPImplementation(name: "Notes", version: "1"))
try catalog.install(
  on: &builder,
  visible: { _, context in context.authorization.subject != nil },
  authorize: { action, _, _ in action.kind == .readOnly ? .read : .denied })
let server = try builder.build()
~~~

위 서버는 승인되지 않은 변경을 거절한다. 쓰기를 허용할 때만 호스트가 기존 사용자 승인과 연결한 .write(MCPCommandID)를 반환한다. [실제 요청 예제](../Tests/MCPDeclarationsTests/DeclarationsTests.swift)에서 중복 거절을 확인할 수 있다.

## Apple 화면

SwiftUI의 기존 바인딩을 MainActor에서 연결한다.

~~~swift
let toggle = MCPControl("setFlag", description: "Set flag", binding: $flag,
                        revision: { isEditable ? revision : nil })
let open = MCPControl("openPanel", description: "Open the panel",
                      revision: { canOpen ? revision : nil },
                      activate: { showPanel() }, verified: { panelIsVisible })
~~~

revision은 계정, 창, 대상, 값과 권한이 바뀔 때 교체하는 공개 가능한 불투명 문자열이다. nil은 해당 컨트롤을 숨긴다. 변경 뒤 새 선언을 조회한다. UIKit과 AppKit에서는 해당 창의 버튼과 같은 함수를 activate에 연결한다. 비동기 저장은 서비스 동작을 쓴다. 이 API는 앱이 노출한 요소만 제어한다.

기존 AppIntent에는 @MCPIntent(.readOnly, description: "Read a label.")을 붙이고 타입의 mcpIntentAction()을 호출한다. [예제](../Tests/MCPDeclarationsTests/AppleTests.swift)는 실제 perform과 반환값을 사용한다. 시스템 인증이나 포그라운드 실행이 필요한 Intent는 직접 실행하지 않는다. 앱 권한은 별도로 검사한다. AppEntity 입력은 기존 ID로 재조회한다. 사용자 검토가 필요한 변경을 단순 조회로 등록하지 않는다. Siri AI의 별도 [프리뷰 배포 조건](https://developer.apple.com/documentation/appintents/siri-ai-developer-preview)은 이 라이브러리의 최소 OS와 구분한다.

서비스와 컨트롤, Intent를 함께 등록할 수 있다. 같은 이름을 두 번 선언하면 현재 숨겨진 동작이어도 등록을 거절한다.

~~~swift
import MCPAppIntents
import MCPControls

let catalog = try await MCPDeclaredTools(sources: [
  store, toggle, open, MCPIntentSource([LabelIntent.self])
])
let actions = try await catalog.available()
~~~

이 목록은 조회 시점의 스냅샷이다. 화면이나 계정이 바뀌면 다시 구성한다. 과거 승인을 새 대상에 재사용하지 않는다. 지원하지 않는 Intent가 있으면 구성 오류를 처리한다.

[설계와 프로토콜 비교](ModernMCP.md)
