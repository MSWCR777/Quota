import {PGlite} from '@electric-sql/pglite'
import {readFileSync} from 'node:fs'
import assert from 'node:assert/strict'
const db=new PGlite()
const id=i=>'00000000-0000-4000-8000-00000000000'+i
await db.exec(`create role anon;create role authenticated;create role service_role;create schema auth;
create table auth.users(id uuid primary key,email text,email_confirmed_at timestamptz default now());
create function auth.uid() returns uuid language sql as $$select current_setting('test.uid')::uuid$$;`)
for(let i=1;i<=4;i++) await db.exec(`insert into auth.users values ('${id(i)}','member${i}@example.test');`)
const sql=readFileSync(new URL('./setup.sql',import.meta.url),'utf8').replace('ADMIN_UUID',id(1))
await db.exec(sql);await db.exec(sql)
async function manage(i,op,n=null,k='a',ids=null){
 await db.exec('set role service_role')
 return db.query('select public.quota_manage($1,$2,$3,$4,$5)',[id(i),op,n?id(n):null,k.repeat(64),ids?.map(id)??null])
}
const end=Math.floor(Date.now()/1000)+86400
async function send(i,k,t,u){
 await db.exec(`set role authenticated; set test.uid='${id(i)}'`)
 return (await db.query(`select public.quota_sync_v2($1,${end},${u},'${id(8)}',current_date,${t}) data`,[k.repeat(64)])).rows[0].data
}
await assert.rejects(manage(2,'list'))
await manage(1,'register',2);await manage(1,'import',3)
await assert.rejects(manage(1,'reset',3))
await assert.rejects(manage(1,'pool',null,'a',[1,1]))
await manage(1,'pool',null,'a',[1,2]);await manage(1,'pool',null,'b',[1,2,3])
await assert.rejects(send(2,'a',1,0),/Change initial/)
await manage(2,'change')
await send(1,'a',100,0)
assert.equal((await send(2,'a',100,20)).remaining,80)
assert.equal((await send(1,'b',0,0)).remaining,100)
assert.equal((await send(1,'b',100,20)).remaining,40)
await assert.rejects(send(3,'a',1,0))
await assert.rejects(db.query(`select public.quota_manage('${id(1)}','list')`))
await assert.rejects(manage(1,'pool',null,'a',[1,3]))
await manage(1,'disable',2);await assert.rejects(send(2,'a',0,0))
await manage(1,'enable',2);await manage(1,'reset',2);await assert.rejects(send(2,'a',0,0))
console.log('PASS: permissions, forced change, reset, roster, isolation and 2/3 shares')
await db.close()
