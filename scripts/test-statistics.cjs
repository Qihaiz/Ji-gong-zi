const fs=require('node:fs');
const html=fs.readFileSync('ji-gong-zi/ji-gong-zi/App__UI_v7.html','utf8');
function runTests(html,oldHTML){
  const checks=[];function ok(name,yes){if(!yes)throw Error("FAIL "+name);checks.push(name)}
  const script=html.match(/<script>([\s\S]*?)<\/script>/)[1];new Function(script);
  ok("inline JavaScript syntax",true);
  function range(s,a,b){const i=s.indexOf(a),j=s.indexOf(b,i+a.length);if(i<0||j<0)throw Error("missing "+a);return s.slice(i,j)}
  const core=range(script,"/* ---------- 工具 ---------- */","/* ---------- 动态同步底部栏高度 ---------- */");
  const pages=range(script,"function renderHome() {","/* ---------- 日历 ---------- */")+range(script,"function renderCal() {",'document.getElementById("cal-prev").addEventListener')+range(script,"function cycleCard(c, now) {","/* ---------- 设置 ---------- */");
  const nodes=Object.create(null),storage={},messages=[];let switches=[];
  const doc={getElementById(id){return nodes[id]??={textContent:"",innerHTML:"",children:[],style:{},querySelectorAll(){return []},hidden:false,open:false}},querySelectorAll(q){if(q.includes("[data-att]")){switches=[...((nodes["cycle-list"]?.innerHTML??"")+(nodes["history-list"]?.innerHTML??"")).matchAll(/data-att="([^"]+)"/g)].map(m=>({key:m[1],click:null,getAttribute(){return this.key},addEventListener(_,fn){this.click=fn}}));return switches}return []}};
  const api=new Function("document","localStorage","postBackupMsg","toast","alert",core+"\n"+pages+"\n"+`todayParts=function(){return {y:2026,m:12,d:7}}; return {setData(r,a,s){records=r;attendance=a;settings={...settings,...s};calCursor={y:2026,m:12};},setMonth(y,m){calCursor={y,m}},get attendance(){return attendance},get settings(){return settings},monthTotals,cycleTotals,cycleOf,monthCycles,fmtAvg,renderHome,renderCal,renderSettle,settlementMonths,monthFruit};`)(doc,{setItem(k,v){storage[k]=v}},m=>messages.push(m),()=>{},()=>{});
  function record(mode,n=0,extra={}){return {duty:false,pm:0,eve:n,eveMode:mode,roomPrice:80,basePay:30,tipCash:0,tipWx:0,other:[],...extra}}
  const r={"2026-11-30":record("fruit"),"2026-12-01":record("rooms",2,{tipCash:10,other:[{amount:20}]}),"2026-12-02":record("rest"),"2026-12-03":record("fruit"),"2026-12-12":record("down",0,{downPay:100,tipWx:30}),"2026-12-21":record("rooms",1),"2026-12-31":record("rooms",2,{hosted:1}),"2026-10-20":record("rooms",1)};
  api.setData(r,{"2026-12":500,"2026-09":400,"2026-11":0},{mode:"ten",attendanceBonus:500});
  let m=api.monthTotals(2026,12);
  ok("monthly raw wage excludes attendance/tips/fruit",m.wage===490);
  ok("monthly average excludes rest",m.days===5&&m.avg===98&&m.restDays===1);
  ok("monthly rooms tips fruit separate",m.rooms===5&&m.tips===40&&m.fruit===120);
  const c=api.monthCycles("2026-12");
  ok("all three cycles in chronological order (last day joins next, default on)",c.map(x=>x.start+".."+x.end).join(",")==="2026-11-30..2026-12-10,2026-12-11..2026-12-20,2026-12-21..2026-12-30");
  ok("cross-year payroll rule intact",c[2].payday==="2027-02-03");
  let t=api.cycleTotals(c[2]);ok("last period base wage and payable distinct (Dec 31 moved to next cycle)",t.wage===80&&t.salary===580&&t.avg===80&&t.attendance===500);
  ok("first two periods no attendance",api.cycleTotals(c[0]).attendance===0&&api.cycleTotals(c[1]).attendance===0);
  ok("Dec 31 belongs to Jan first cycle, pays Jan 13",api.cycleOf("2026-12-31").start==="2026-12-31"&&api.cycleOf("2026-12-31").end==="2027-01-10"&&api.cycleOf("2026-12-31").payday==="2027-01-13");
  api.settings.lastDayNextCycle=false;ok("switch off restores original cycles",api.monthCycles("2026-12").map(x=>x.start+".."+x.end).join(",")==="2026-12-01..2026-12-10,2026-12-11..2026-12-20,2026-12-21..2026-12-31");api.settings.lastDayNextCycle=true;
  api.renderHome();ok("home stats current cycle only",nodes["hero-period-wage"].textContent==="¥180"&&nodes["hero-rooms"].textContent==="2 间"&&nodes["hero-days"].textContent==="3 天");
  api.renderCal();ok("calendar monthly metrics only",nodes["cal-stat-wage"].textContent==="¥490"&&nodes["cal-stat-avg"].textContent==="¥98.00"&&nodes["cal-stat-fruit"].textContent==="¥120");
  api.setMonth(2026,10);api.renderCal();ok("calendar switching month refreshes statistics",nodes["cal-stat-wage"].textContent==="¥80"&&nodes["cal-stat-avg"].textContent==="¥80.00");
  api.setMonth(2026,8);api.renderCal();ok("zero work days average is zero",nodes["cal-stat-avg"].textContent==="¥0.00");
  api.renderSettle();let current=nodes["cycle-list"].innerHTML,history=nodes["history-list"].innerHTML;
  ok("current settlement three cards ordered",current.indexOf("第一期统计")<current.indexOf("第二期统计")&&current.indexOf("第二期统计")<current.indexOf("第三期统计"));
  ok("only last period has attendance switch",(current.match(/data-att=/g)||[]).length===1&&current.includes('data-att="2026-12"'));
  ok("history default closed",!nodes["history-settle"].open&&!nodes["history-settle"].hidden);
  ok("attendance-only and past months kept",history.includes("2026年9月")&&history.includes('data-att="2026-09"')&&history.includes("2026年11月"));
  ok("fruit separate",nodes["fruit-list"].innerHTML.includes("本月水果间结算")&&nodes["fruit-list"].innerHTML.includes("2027年1月3日")&&history.includes("2026年11月水果间"));
  const last=()=>switches.find(b=>b.key==="2026-12");last().click();ok("switch off changes payable only",api.cycleTotals(c[2]).salary===80&&api.cycleTotals(c[2]).avg===80&&!Object.prototype.hasOwnProperty.call(api.attendance,"2026-12"));
  last().click();ok("switch on locks current bonus and saves",api.attendance["2026-12"]===500&&JSON.parse(storage["ktv-wage-v1"]).attendance["2026-12"]===500&&messages.at(-1)==="dataSaved");
  api.settings.attendanceBonus=600;ok("later settings do not change locked historical bonus",api.cycleTotals(c[2]).attendance===500&&api.attendance["2026-09"]===400);
  api.settings.mode="month";api.renderSettle();const mc=api.monthCycles("2026-12");ok("monthly settlement single card retains switch",mc.length===1&&mc[0].payday==="2027-01-03"&&(nodes["cycle-list"].innerHTML.match(/data-att=/g)||[]).length===1&&api.cycleTotals(mc[0]).salary===990);
  ok("no monthly details or duplicate stats",!html.includes('id="cal-list"')&&!html.includes('id="stat-best"')&&!html.includes('id="hero-month"'));
  ok("only current months expanded markup",/<details id="history-settle" hidden>/.test(html));
  if(oldHTML){for(const name of ["saveState","loadState","getBackupPreparation","getBackupJSON","getManualBackupJSON","setAutoBackupStatus","postBackupMsg"]){const re=new RegExp("function "+name+"\\([^)]*\\) \\{[\\s\\S]*?\\n\\}");ok(name+" unchanged",html.match(re)?.[0]===oldHTML.match(re)?.[0])}}
  return checks;
}
const checks=runTests(html);for(const c of checks)console.log('PASS '+c);console.log(checks.length+' statistics regression checks passed');
