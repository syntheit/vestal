// The environment holds the store instead of a closure.
import {readFileSync as r, writeFileSync as w} from 'fs'
const edit=(p,...pairs)=>{let s=r(p,'utf8');for(const [a,b] of pairs){if(!s.includes(a))throw p+a;s=s.replaceAll(a,()=>b)}w(p,s)}
const D='Sources/VestalMac/Render/'
edit(D+'RenderStageView.swift',['.environment(\\.renderSend, store.send)','.environment(\\.renderStore, store)'])
edit(D+'RenderNodeView.swift',['@Environment(\\.renderSend) private var send','@Environment(\\.renderStore) private var store'],
 ['style: style, send: send))','style: style, store: store))'],['    let send: (RenderInput) -> Void','    let store: RenderStore?'],['{ send(.invoke','{ store?.send(.invoke'])
edit(D+'RenderStyle.swift',['private struct RenderSendKey: EnvironmentKey {\n    static let defaultValue: (RenderInput) -> Void = { _ in }','private struct RenderStoreKey: EnvironmentKey {\n    static let defaultValue: RenderStore? = nil'],
 [`    /// Where clicks go (\`invoke\`, and \`escape\` from the scrim).
    var renderSend: (RenderInput) -> Void {
        get { self[RenderSendKey.self] }
        set { self[RenderSendKey.self] = newValue }`,`    /// Where clicks go. Not its \`send\`: a closure counts as new every time it
    /// is set, and every node would be drawn again.
    var renderStore: RenderStore? {
        get { self[RenderStoreKey.self] }
        set { self[RenderStoreKey.self] = newValue }`])
