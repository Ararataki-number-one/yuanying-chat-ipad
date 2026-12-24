// Original compass mark. Opaque sRGB PNG with 4x antialiasing.
import { deflateSync, crc32 } from 'node:zlib'
import { writeFileSync } from 'node:fs'

const size = 1024
const data = Buffer.alloc((size * 3 + 1) * size)
const paper = [249, 253, 255]
function mark(x,y) {
  let r = Math.hypot(x, y)
  let tint = (x + 1.5*y + 1280)/2560
  let base = [12 + 7*tint, 172 - 109*tint, 255 - 52*tint]
  let a = (x - y) / Math.SQRT2
  let b = (x + y) / Math.SQRT2
  if (Math.abs(a)/275 + Math.abs(b)/108 < 1) {
    if (r < 33) return [13,108,220]
    if (a > 0) return b < 0 ? paper : [203,235,255]
    return b < 0 ? [103,187,252] : [154,216,255]
  }
  if (Math.abs(r - 364) < 22) return paper
  const angle = Math.atan2(y,x) * 16 / Math.PI
  if (Math.abs(angle-Math.round(angle))*r*0.196 < 7 &&
      r < 321 && r > (Math.round(angle)%8 === 0 ? 260 : 297)) return [195,231,255]
  return base
}
let i=0
for(let y=0; y<size; y++) {
  i++
  for(let x=0; x<size; x++) {
    const total = [0,0,0]
    for(let dx=0; dx<4; dx++) for(let dy=0; dy<4; dy++) {
      const shade=mark(x-512+(dx+.5)/4, y-512+(dy+.5)/4)
      for(let c=0;c<3;c++) total[c]+=shade[c]
    }
    for(const v of total) data[i++]=Math.round(v/16)
  }
}
function u32(n){const b=Buffer.alloc(4); b.writeUInt32BE(n); return b}
function chunk(label,bytes) {
  const b=Buffer.concat([Buffer.from(label),bytes])
  return Buffer.concat([u32(bytes.length),b,u32(crc32(b))])
}
const png = Buffer.concat([
  Buffer.from('89504e470d0a1a0a','hex'),
  chunk('IHDR',Buffer.concat([u32(size),u32(size),Buffer.from([8,2,0,0,0])])),
  chunk('sRGB',Buffer.from([0])),
  chunk('IDAT',deflateSync(data,{level:9})),
  chunk('IEND',Buffer.alloc(0))
])
writeFileSync(new URL('../PocketChatIPad/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png', import.meta.url),png)
