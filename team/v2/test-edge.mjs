import assert from 'node:assert/strict'
let handler,admin=false,writes=0
globalThis.Deno={env:{get:k=>k==='SUPABASE_URL'?'https://example.test':'fake'},serve:f=>handler=f}
globalThis.fetch=async (url,opts)=>{
 const body=opts.body?JSON.parse(opts.body):{}
 if(url.endsWith('/user')&&opts.method==='GET')return Response.json({id:'u',email:'a@example.test',email_confirmed_at:1})
 if(url.endsWith('quota_manage')){
  assert.equal(body.actor,'u')
  if(!admin&&body.op!=='change')return Response.json({message:'Forbidden'},{status:403})
  return Response.json({})
 }
 if(url.includes('token?'))return Response.json({user:{id:'u'},access_token:'fresh'})
 writes++
 return Response.json({id:'new'})
}
await import('./index.ts')
async function send(data,token='test'){
 return handler(new Request('https://example.test',{method:'POST',headers:token?{authorization:'Bearer '+token}:{},body:JSON.stringify(data)}))
}
const body={op:'create',actor:'fake',email:'a@example.test',password:'test-only-12345'}
assert.equal((await send(body,null)).status,401)
assert.equal((await send(body)).ok,false)
assert.equal(writes,0)
assert.equal((await send({...body,op:'change',current:'old'})).ok,true)
admin=true
assert.equal((await send(body)).ok,true)
assert.equal(writes,2)
console.log('PASS: edge authentication, owner check, change and create')
