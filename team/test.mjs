// node test.mjs after installing @electric-sql/pglite in a scratch directory.
import {PGlite} from '@electric-sql/pglite'
import {readFileSync} from 'node:fs'
import assert from 'node:assert/strict'
const db=new PGlite()
await db.exec(`create role anon; create role authenticated; create schema auth;
create table auth.users(id uuid primary key,email text);
create function auth.uid() returns uuid language sql as $$select current_setting('test.uid')::uuid$$;`)
const setup=readFileSync(new URL('./setup.sql',import.meta.url),'utf8')
await db.exec(setup); await db.exec(setup)
const id=i=>'00000000-0000-4000-8000-00000000000'+i
for(let i=1;i<=3;i++) await db.exec(`insert into auth.users values ('${id(i)}','member${i}@example.test');
insert into quota_private.members(slot,uid,nickname) values(${i},'${id(i)}','user${i}');`)
const deadline=Math.floor(Date.now()/1000)+86400
async function send(i,t,u,d=deadline){
 await db.exec(`set role authenticated; set test.uid='${id(i)}'`)
 return (await db.query(`select public.quota_sync(${d},${u},'${id(7)}',(now() at time zone 'utc')::date,${t}) data`)).rows[0].data
}
await assert.rejects(send(4,1,0))
await assert.rejects(db.query('select * from quota_private.dashboard'))
await send(1,0,0)
await send(1,300,60); await send(2,200,60); await send(3,100,60)
for(const i of [1,2,3]){
 const v=await send(i,0,58)
 assert.equal(v.remaining,30*i-20); assert.equal(v.name,'user'+i)
 assert.equal(v.members.length,3)
 assert.equal(v.members[1].label,'member2@example.test')
 assert.equal(v.members.filter(m=>m.mine).length,1)
 assert.deepEqual(v.members.map(m=>m.remaining),[10,40,70])
 assert.deepEqual(Object.keys(v.members[0]).sort(),['label','mine','remaining','synced','tokens'])
 assert.equal(v.tokens,(4-i)*100)
}
await assert.rejects(send(1,1,5,deadline+1))
assert.equal((await send(1,300,80)).remaining,0)
await db.exec('reset role; update quota_private.members set enabled=false where slot=2')
await assert.rejects(send(2,50,80))
console.log('PASS: isolation, split, retry, overage, period mismatch, disabled users')
await db.exec("reset role")
await db.exec(readFileSync(new URL('./admin.sql',import.meta.url),'utf8'))
await db.close()
