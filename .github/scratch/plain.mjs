import {readFileSync as r, writeFileSync as w} from 'fs'
const p='Sources/VestalMac/Render/RenderNodeView.swift'; let s=r(p,'utf8')
const rep=(a,b)=>{if(!s.includes(a))throw a;s=s.replace(a,()=>b)}
rep(`        if node.action {
            let id = node.id
            named.content`,`        if !node.clip, node.opacity >= 1, node.alt == nil, !node.action {
            // Most nodes. Each modifier above costs a branch when a page is built.
            boxed
        } else if node.action {
            let id = node.id
            named.content`)
w(p,s)
