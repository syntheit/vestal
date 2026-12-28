import {readFileSync as r, writeFileSync as w} from 'fs'
const p='Sources/VestalMac/Render/RenderStageView.swift'; let s=r(p,'utf8')
const rep=(a,b)=>{if(!s.includes(a))throw a;s=s.replace(a,()=>b)}
const i=s.indexOf('            if let popup = store.popup {'), j=s.indexOf('        .coordinateSpace(name')
const block=s.slice(i,j) // ends with "        }\n"
s=s.slice(0,i)+'        }\n        .overlay {\n            // Beside the pages, so its animation leaves them alone.\n            StageLayout {\n'
 +block.replace(/        }\n$/,'').replace(/^(?=.)/gm,'    ')+'            }\n            // the original popup animation.\n            .animation(.easeInOut(duration: 0.18), value: store.popup?.handle.id)\n        }\n'+s.slice(j)
rep('        // the original popup animation.\n        .animation(.easeInOut(duration: 0.18), value: store.popup?.handle.id)\n        .environment','        .environment')
w(p,s)
