// Supabase Edge Function: quota-admin. Never distribute service credentials.
const base = Deno.env.get("SUPABASE_URL")!
const secret = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!
const headers = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization,apikey,content-type",
  "Access-Control-Allow-Methods": "POST,OPTIONS",
  "Cache-Control": "no-store"
}
const reply = (body:unknown,status=200)=>Response.json(body,{status,headers})
async function api(path:string, body?:unknown, token=secret, method="POST"){
  const r=await fetch(base+path,{method,redirect:"error",
    headers:{apikey:secret,Authorization:"Bearer "+token,"Content-Type":"application/json"},
    body:body===undefined?undefined:JSON.stringify(body)})
  if(!r.ok){
    const error=await r.json().catch(()=>({}))
    const msg=error.message
    throw new Error(["Week active","Forbidden","Unknown user","Invalid roster"].includes(msg)?msg:
      r.status===422?"Email or password rejected":"Request rejected")
  }
  return r.json()
}
Deno.serve(async req=>{
  if(req.method==="OPTIONS")return new Response(null,{headers})
  if(req.method!=="POST"||!secret||!base)return reply({error:"Unavailable"},405)
  const token=req.headers.get("authorization")?.match(/^Bearer (\S+)$/i)?.[1]
  if(!token)return reply({error:"Please sign in"},401)
  try{
    const user=await api("/auth/v1/user",undefined,token,"GET")
    if(!user.id||!user.email_confirmed_at)return reply({error:"Please sign in"},401)
    const {op,email,password,current,target,pool,seats}=await req.json()
    const manage=(action:string,args:Record<string,unknown>={})=>
      api("/rest/v1/rpc/quota_manage",{actor:user.id,op:action,...args})
    if(op==="change"){
      if(!current||!password||password===current||typeof password!=="string"||password.length<12)return reply({error:"Password"},400)
      const fresh=await api("/auth/v1/token?grant_type=password",{email:user.email,password:current})
      if(fresh.user.id!==user.id) return reply({error:"Forbidden"},403)
      await api("/auth/v1/user",{password},fresh.access_token,"PUT")
      return reply(await manage("change"))
    }
    // Verify ownership before any admin Auth operation, including creation.
    const list=await manage("list")
    if(op==="list")return reply(list)
    if(op==="pool")return reply(await manage(op,{pool,seats}))
    if(["import","disable","enable"].includes(op))return reply(await manage(op,{target}))
    if(typeof password!=="string"||password.length<12)return reply({error:"Password"},400)
    if(op==="create" && typeof email==="string"){
      const created=await api("/auth/v1/admin/users",{email,password,email_confirm:true})
      return reply(await manage("register",{target:created.id}))
    }
    if(op==="reset" && typeof target==="string" && /^[a-f0-9-]{36}$/i.test(target)){
      const updated=await manage("reset",{target})
      await api("/auth/v1/admin/users/"+target,{password},secret,"PUT")
      return reply(updated)
    }
    return reply({error:"Forbidden"},403)
  }catch(e){
    const msg=e instanceof Error ? e.message : ""
    return reply({error:["Week active","Forbidden","Unknown user","Invalid roster","Email or password rejected"].includes(msg)?msg:"Request rejected"},400)
  }
})
