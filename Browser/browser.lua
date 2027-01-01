-- Optional browser UI. No network request or process is started while loading this module.
return function(env)
 local ffi,json,imgui,gui,u8=env.ffi,env.json,env.imgui,env.gui,env.u8
 local fill=env.fill or function(dl,...) dl:AddRectFilled(...) end
 local root=env.root
 local state={started=false,mode='embedded',installing=false,seq=0,queue={},status={},last_poll=-10,last_write=-10,last_draw=-10,address='',message='',sites={}}
 local retry={}
 local kernel=ffi.load('kernel32')
 local user=ffi.load('user32')
 pcall(ffi.cdef,[[
  unsigned long __stdcall GetCurrentProcessId(void);
  unsigned long __stdcall GetWindowThreadProcessId(void*,unsigned long*);
  int __stdcall MoveFileExA(const char*,const char*,unsigned long);
 ]])
 local pid=tonumber(kernel.GetCurrentProcessId())
 local pipe,pipeBuffer,pipeSize,pipeFailed
 local function unplug()
  if pipe then kernel.CloseHandle(pipe) end
  pipe=nil;state.pipe=false
 end
 local function connect(result)
  if pipe or pipeFailed or not result.pipe or not result.pid or state.mode=='external' then return end
  pipeFailed=true
  for _,decl in ipairs({
   'void* __stdcall CreateFileA(const char*,unsigned long,unsigned long,void*,unsigned long,unsigned long,void*);',
   'int __stdcall SetNamedPipeHandleState(void*,unsigned long*,void*,void*);',
   'int __stdcall GetNamedPipeServerProcessId(void*,unsigned long*);',
   'int __stdcall PeekNamedPipe(void*,void*,unsigned long,void*,unsigned long*,void*);',
   'int __stdcall ReadFile(void*,void*,unsigned long,unsigned long*,void*);',
   'int __stdcall WriteFile(void*,const void*,unsigned long,unsigned long*,void*);',
   'int __stdcall CloseHandle(void*);'
  }) do pcall(ffi.cdef,decl) end
  local h=kernel.CreateFileA([[\\.\pipe\SHWeb2-]]..tonumber(result.pid),3221225472,0,nil,3,0x100000,nil)
  if h==ffi.cast('void*',-1) then return end
  local id,mode=ffi.new('unsigned long[1]'),ffi.new('unsigned long[1]',3)
  if kernel.GetNamedPipeServerProcessId(h,id)==0 or tonumber(id[0])~=tonumber(result.pid) or kernel.SetNamedPipeHandleState(h,mode,nil,nil)==0 then kernel.CloseHandle(h);return end
  pipeBuffer=ffi.new('char[65536]');pipeSize=id;pipe=h;state.pipe=true;state.sent=nil;state.last_write=-10
 end
 local function receive()
  local newest
  for n=1,16 do
   if kernel.PeekNamedPipe(pipe,nil,0,nil,pipeSize,nil)==0 then unplug();state.sent=nil;break end
   if pipeSize[0]==0 then break end
   if kernel.ReadFile(pipe,pipeBuffer,65536,pipeSize,nil)==0 or pipeSize[0]==0 then unplug();state.sent=nil;break end
   newest=ffi.string(pipeBuffer,pipeSize[0])
  end
  if newest then local ok,obj=pcall(json.decode,newest);if ok and type(obj)=='table' then return obj end end
 end
 local private_files={['pc2.json']=true,['stars.json']=true,['history.json']=true,['player.json']=true,['control.json']=true,['status.json']=true,['host-error.json']=true,['sites.json']=true}
 local function path(name)
  local base=private_files[name] and env.private_root or root
  return base..'/'..name
 end
 local function read(name)
  local file,_,errno=io.open(path(name),'rb')
  if not file then return nil,errno==2 and 'missing' or 'unreadable' end
  local body=file:read(65537);file:close();if not body or #body>65536 then return nil end
  local ok,value=pcall(json.decode,body);return ok and type(value)=='table' and value or nil
 end
 local function write(name,value)
  local ok,body=pcall(json.encode,value);if not ok or #body>65536 then return false end
  if pipe and name=='control.json' then
   if kernel.WriteFile(pipe,body,#body,pipeSize,nil)~=0 and pipeSize[0]==#body then return true end
   unplug()
  end
  local temporary=path(name)..'.lua.tmp';local file=io.open(temporary,'wb');if not file then return false end
  local written=file:write(body);local closed=file:close()
  if not written or not closed then os.remove(temporary);return false end
  if kernel.MoveFileExA(temporary,path(name),9)~=0 then return true end
  os.remove(temporary)
  return false
 end
 local function exists(name)local file=io.open(path(name),'rb');if not file then return false end;file:close();return true end
 local function deps()return exists('ready.json') and exists('Microsoft.Web.WebView2.Core.dll') and exists('Microsoft.Web.WebView2.WinForms.dll') and exists('WebView2Loader.dll') end
 local function text(value)local ok,result=pcall(function()return u8:decode(tostring(value or ''))end);return ok and result or '' end
 local preferences=read('preferences.json')
 if preferences and (preferences.browser_mode=='external' or preferences.browser_mode=='embedded') then state.mode=preferences.browser_mode end
 if preferences and (preferences.search_engine=='yandex' or preferences.search_engine=='google') then state.search_engine=preferences.search_engine end
 local function preferences_save(engine,mode)
  state.settings_message_at=os.clock()
  if not write('preferences.json',{version=1,search_engine=engine,browser_mode=mode}) then
   state.message='Не удалось сохранить настройки браузера.'
   state.settings_message=state.message
   return false
  end
  state.settings_message=nil;state.message=''
  return true
 end
 local function select_search(engine)
  if engine~='yandex' and engine~='google' then return end
  if preferences_save(engine,state.pending_mode or state.mode) then state.search_engine=engine end
 end
 local function valid_url(value)
  if type(value)~='string' then return nil end
  value=value:match('^%s*(.-)%s*$')
  if #value==0 or #value>2048 or value:find('[%z\1-\32\127]') then return nil end
  value=value:gsub('^([Hh][Tt][Tt][Pp][Ss]?)://',function(scheme)return scheme:lower()..'://' end)
  if not value:find('://',1,true) then
   if value:find(':',1,true) and not value:match('^[^:]+:%d+[/#?]?') then return nil end
   value='https://'..value
  end
  local authority=value:match('^https?://([^/%?#]+)')
  if not authority or authority:find('@',1,true) or authority:find('[\\<>"\']') then return nil end
  if #value>2048 then return nil end
  if authority:find(':',1,true) then
   local host,port=authority:match('^([^:]+):(%d+)$')
   if not host then host,port=authority:match('^(%[[%x:%.]+%]):(%d+)$') end
   if not host and not authority:match('^%[[%x:%.]+%]$') then return nil end
   if port and (tonumber(port)<1 or tonumber(port)>65535) then return nil end
  end
  return value
 end
 local builtins={{name=u8'Форум Arizona',url='https://forum.arizona-rp.com/',kind='forum'},{name='YouTube',url='https://www.youtube.com/',kind='youtube'}}
 local function load_sites()
  local sites={builtins[1],builtins[2]}
  local stored,reason=read('sites.json')
  if not stored and reason~='missing' then return false end
  if stored then
   if stored.version~=1 or type(stored.sites)~='table' then return false end
   for key in pairs(stored.sites) do
    if type(key)~='number' or key%1~=0 or key<1 or key>#stored.sites then return false end
   end
   for index=1,#stored.sites do
    local site=stored.sites[index]
    if #sites>=32 then return false end
    if type(site)=='table' and type(site.name)=='string' and #site.name>0 and #site.name<=96 and not site.name:find('[%z\1-\31\127]') then
     local url=valid_url(site.url)
     if not url then return false end
     sites[#sites+1]={name=site.name,url=url,kind='custom'}
    else return false end
   end
  end
  state.sites=sites
  return true
 end
 state.sites={builtins[1],builtins[2]}
 local sites_error='Не удалось прочитать плитки. Проверьте sites.json.'
 if not load_sites() then state.message=sites_error end
 local function save_sites(sites)
  local custom={}
  for i=3,#sites do custom[#custom+1]={name=sites[i].name,url=sites[i].url} end
  if not write('sites.json',{version=1,sites=custom}) then state.edit_error='Не удалось сохранить сайты. Попробуйте ещё раз.';return false end
  state.sites=sites;return true
 end
 local function launch(args,show)
  if not exists('StateHelperBrowser.exe') then state.message='Файл браузера не найден. Восстановите файлы StateHelper.';return false end
  local handle=env.shell32.ShellExecuteA(nil,'open',path('StateHelperBrowser.exe'),args,root,show or 0)
  if tonumber(ffi.cast('intptr_t',handle))<=32 then state.message='Windows не смогла запустить браузер.';return false end
  return true
 end
 local function command(action,url)
  if #state.queue>=128 then state.message='Очередь браузера заполнена. Повторите действие.';return false end
  state.seq=state.seq+1;state.queue[#state.queue+1]={seq=state.seq,action=action,url=url};state.last_write=-10
  return true
 end
 local max_tabs=6
 local L=env.layout
 local function tab_layout(width)
  local tabs=type(state.status.tabs)=='table' and state.status.tabs or {}
  local tab_width=math.min(180,math.floor((width-48)/math.max(1,#tabs))-4)
  return tabs,tab_width,8+#tabs*(tab_width+4)
 end
 local library={history={},stars={},icons={}}
 local function persist(key)
  if key=='history' and not state.persistent then return end
  write(key..'.json',library[key])
 end
 local function remember(key,url,title,toggle)
  url=valid_url(url);if not url then return end
  local list=library[key]
  local found=false
  for n=#list,1,-1 do if list[n].url==url then table.remove(list,n);found=true end end
  if not (toggle and found) then table.insert(list,1,{url=url,title=type(title)=='string' and #title<=180 and title or ''}) end
  local size=0
  for n,item in ipairs(list) do
   size=size+#item.url+#item.title+60
   if size>30000 or n>100 then for i=#list,n,-1 do table.remove(list,i) end;break end
  end
  persist(key)
 end
 local start,close,open_site,submit_address
 local function feedback(msg)
  state.feedback=msg;state.feedback_until=os.clock()+3
 end
 local o={opacity=100,hide=true,vertical=false,seek=5,compact=false,tabsBelow=false,
          restore=true,private=false,auto=true,eco=false,fpslimit=0,memorymb=0}
 local modes={fpslimit={0,15,30,60},memorymb={0,512,1024,2048},seek={5,10}}
 local function cycle(key)
  local values=modes[key]
  for n,v in ipairs(values) do if v==o[key] then return values[n%#values+1] end end
  return values[1]
 end
 do
  local prefs=read('pc2.json') or {}
  for k,v in pairs(o) do
   if type(v)=='boolean' and type(prefs[k])=='boolean' then o[k]=prefs[k] end
  end
  if prefs.restoreChoice~=true then o.restore=true end
  o.restoreChoice=true
  for k,values in pairs(modes) do
   for _,n in ipairs(values) do if prefs[k]==n then o[k]=n end end
  end
  o.opacity=math.min(100,math.max(40,math.floor(tonumber(prefs.opacity) or 100)))
  for _,k in ipairs({'wide','tall','cinema'}) do
   local r=prefs[k]
   if type(r)=='table' and tonumber(r.x) and tonumber(r.y) and tonumber(r.w) and tonumber(r.h) then
    o[k]={x=tonumber(r.x),y=tonumber(r.y),w=tonumber(r.w),h=tonumber(r.h)}
   end
  end
 end
 state.options=o
 local function save_options()
  state.sent=nil;state.wake=true
  if not write('pc2.json',o) then feedback('Не удалось сохранить настройки');return false end
  return true
 end
 local function rect_key()return state.cinema and 'cinema' or o.vertical and 'tall' or 'wide' end
 local function save_rect()
  local r=state.overlay_rect
  if state.mini and r then o[rect_key()]={x=r.x,y=r.y,w=r.w,h=r.h};save_options() end
 end
 local function mini_rect()
  local r,old=state.overlay_rect,state.saved_rect
  if not r or not old then return end
  local preset=o[rect_key()]
  if preset then r.x,r.y,r.w,r.h=preset.x,preset.y,preset.w,preset.h
  elseif state.cinema then
   local sw,sh=state.screen_w or 1280,state.screen_h or 800
   r.w=math.floor(math.min(sw*.83,(sh*.86-44)*16/9))
   r.h=math.floor(r.w*9/16)+44
   r.x=math.floor((sw-r.w)/2);r.y=math.floor((sh-r.h)/2)
  else
   r.w=o.vertical and 300 or math.min(420,old.w)
   r.h=math.floor(r.w*(o.vertical and 16/9 or 9/16))+44
   r.x=old.x+old.w-r.w;r.y=old.y
  end
  state.sent=nil;state.wake=true
 end
 local function first_action()
  return o.restore and state.persistent and state.mode=='embedded' and 'restore' or 'navigate'
 end
 local function suggest(value)
  if state.status.incognito or type(value)~='string' or #value<2 or not state.address_edit then return end
  local key=value:lower():gsub('^https?://',''):gsub('^www%.','')
  if #key<2 then return end
  for _,it in ipairs(library.history) do
   if it.url~=value and it.url:lower():gsub('^https?://',''):gsub('^www%.',''):sub(1,#key)==key then return it.url end
  end
 end
 local notices={empty='В этой сессии нет закрытых вкладок',pinned='Сначала открепите вкладку',limit='Открыто 6 вкладок',cleared='Выбранные данные удалены',
  save_error='Не удалось сохранить вкладки',restore_error='Ошибка восстановления вкладок',clean_error='Не удалось удалить данные',
  rights='Разрешения изменены. Обновите страницу.'}
 local function notice(old,new)
  if new.notice_id and new.notice_id>0 and old.notice_id~=new.notice_id then
   local msg=notices[new.notice]
   if msg then feedback(msg) elseif new.notice=='zoom' then feedback('Масштаб '..tostring(new.zoom)..'%') end
  end
 end
 local function load_library()
  state.persistent=env.keep_cookies() and not o.private
  for _,key in ipairs({'stars','history'}) do
   library[key]={}
   local saved=(key=='stars' or state.persistent) and read(key..'.json')
   if type(saved)=='table' then for _,it in ipairs(saved) do
    if type(it)=='table' and valid_url(it.url) and type(it.title)=='string' then table.insert(library[key],it) end
   end end
  end
  local prefs=read('player.json') or {}
  state.volume=math.max(0,math.min(100,tonumber(prefs.volume) or 100))
  state.speed=math.max(25,math.min(250,tonumber(prefs.speed) or 100))
  state.panel=nil;state.offset=0;state.mini=false;state.saved_rect=nil
 end
 local function forget_icon(id)
  local old=library.icons[id]
  if old and old.value then pcall(imgui.ReleaseTexture,old.value) end
  library.icons[id]=nil
 end
 local function sync_features(old,new)
  if not new.rich then return end
  notice(old,new)
  if new.code~='loading' then state.loading_at=nil
  elseif not state.loading_at or old.active_tab~=new.active_tab or old.url~=new.url then state.loading_at=os.clock() end
  if state.panel=='rights' and state.permissions_origin~=new.origin then state.panel='data';state.offset=0;state.permissions_origin=nil end
  if new.code=='no_video' then state.cinema=false end
  if not old.rich then
   command('volume',tostring(state.volume));command('speed',tostring(state.speed))
  end
  if not new.incognito and new.code=='ready' and (old.url~=new.url or old.code~='ready') and new.url~='' and new.url~='about:blank' then remember('history',new.url,new.title) end
  if new.mini and not state.mini and state.overlay_rect then
   local r=state.overlay_rect
   state.saved_rect={x=r.x,y=r.y,w=r.w,h=r.h}
   mini_rect()
   state.panel=nil;state.address_edit=false
  elseif not new.mini and state.saved_rect then state.overlay_rect=state.saved_rect;state.saved_rect=nil;state.cinema=false end
  state.mini=new.mini==true
  for id in pairs(library.icons) do
   local exists=false
   for _,t in ipairs(new.tabs or {}) do if t.id==id and t.icon==library.icons[id].rev then exists=true end end
   if not exists then forget_icon(id) end
  end
 end
 local function icon(tab)
  if type(tab.icon)~='number' or tab.icon<1 or type(tab.id)~='number' then return end
  if not library.icons[tab.id] then
   local ok,v=pcall(imgui.CreateTextureFromFile,env.private_root..'/icon-'..tab.id..'.png')
   library.icons[tab.id]={rev=tab.icon,value=ok and v}
  end
  return library.icons[tab.id].value
 end
 local function panel(mode)
  state.permissions_origin=mode=='rights' and state.status.origin or nil
  state.panel=mode;state.offset=0;state.wake=true;state.address_edit=false
 end
 local function action(key,v)
  local st=state.status
  if key=='panel' then panel(v);return
  elseif key=='option' then
   if v=='restore' then
    if not state.persistent then feedback('В приватном режиме сеанс не сохраняется');return end
    o.restore=not o.restore
    if not save_options() then o.restore=not o.restore;return end
    command('save_session',o.restore and '1' or '0')
   elseif modes[v] then o[v]=cycle(v);save_options()
   elseif type(o[v])=='boolean' and v~='private' then
    o[v]=not o[v];save_options()
    if v=='vertical' and state.mini then state.cinema=false;mini_rect();panel(nil) end
   end
   return
  elseif key=='restart' then
   if not env.keep_cookies() then feedback('Включите cookies в настройках хелпера');return end
   o.private=not o.private
   if not save_options() then o.private=not o.private;return end
   close('privacy');state.pending_mode='embedded';state.reopen_at=os.clock()+1;state.pending_url=''
   return
  elseif key=='opacity' then o.opacity=math.max(40,math.min(100,o.opacity+v));save_options();return
  elseif key=='cinema' then
   panel(nil)
   if state.mini and state.cinema then state.cinema=false;mini_rect();return end
   state.cinema=true
   if state.mini then mini_rect();return end
   key='mini'
  elseif key=='mini' then state.cinema=false
  elseif key=='zoom' or key=='seek' then command(key,tostring(v));state.wake=true;return
  elseif key=='right' then
   if st.origin and st.origin==state.permissions_origin and st.origin:match('^https://') then command(key,st.origin..'|'..tostring(v)) end
   return
  elseif key=='ask' then state.clean_kind=v;panel('confirm');return
  elseif key=='clean' then
   if v=='history' and not st.incognito then library.history={};persist('history') end
   command('clean',v);panel('data');return
  end
  if key=='zoom_reset' then command('zoom','0');return end
  if key=='menu' then panel(not state.panel and 'menu' or nil);return end
  if key=='history' and st.incognito then feedback('История инкогнито не сохраняется');return end
  if key=='history' or key=='stars' then panel(key);return end
  if key=='star' then
   if valid_url(st.url) then remember('stars',st.url,st.title,true) else feedback('Сначала откройте сайт') end
   if state.panel=='menu' then panel(nil) end
   return
  end
  if key=='clear' then library.history={};persist('history');return end
  if key=='volume' or key=='speed' then
   if key=='volume' and not state.panel then feedback('Громкость '..math.max(0,math.min(100,state.volume+v))..'%') end
   state[key]=math.min(key=='speed' and 250 or 100,math.max(key=='speed' and 25 or 0,state[key]+v))
   write('player.json',{volume=state.volume,speed=state.speed})
   command(key,tostring(state[key]));return
  end
  if key=='mini' and st.fullscreen then command('pointer',json.encode({type='exitFullscreen'})) end
  if key~='mute' and key~='media' then panel(nil) end
  state.wake=true;command(key,v and tostring(v) or nil)
 end
 local function tab_at(x,y)
  if o.tabsBelow then y=y-(L.content-L.title) end
  if state.mini or state.status.fullscreen or y<L.title+2 or y>=L.title+L.tabs-4 then return end
  local tabs,w=tab_layout(state.overlay_rect.w)
  for i,t in ipairs(tabs) do
   local left=8+(i-1)*(w+4)
   if x>=left and x<left+w then return t.id,i-1,not t.pin and x>=left+w-23 end
  end
 end
 local function panel_width(r)return math.min(358,r.w-24) end
 local function panel_rows()
  local rows,st,p={},state.status,state.panel
  local function add(label,key,hint,param)rows[#rows+1]={label,key or 'none',hint or '',param} end
  local function sub(label,name,hint)add(label,'panel',hint or '>',name) end
  local function option(label,name,hint)
   add(label,'option',hint or (o[name] and 'Вкл.' or 'Выкл.'),name)
  end
  local t={}
  for _,tab in ipairs(st.tabs or {}) do if tab.id==st.active_tab then t=tab end end
  if p=='settings' then
   add('К меню','menu','<')
   if st.code=='loading' then add('Остановить загрузку','stop') end
   add(state.mini and 'Обычное окно' or 'Мини-плеер' ,'mini','Ctrl+Shift+M')
   add(state.cinema and state.mini and 'Вернуться к мини-плееру' or 'Кинорежим','cinema')
   sub('Видео и звук','player',state.volume..'%')
   sub('Вкладки и вид','tabs')
   sub('Данные и разрешения','data')
   sub('Производительность','perf')
   return rows
  end
  if p=='stars' or p=='history' then add('К меню','menu','<')
  else sub('К настройкам','settings','<') end
  if p=='player' then
   add('Пуск / пауза','media','Ctrl+Space')
   add('Громкость','volume',state.volume..'%')
   add(t.muted and 'Включить звук вкладки' or 'Без звука','mute','Ctrl+Shift+U')
   add('Прозрачность','opacity',(100-o.opacity)..'%')
   option('Формат мини-плеера','vertical',o.vertical and '9:16' or '16:9')
   option('Автоскрытие рамки','hide')
   option('Перемотка стрелками','seek',o.seek..' с')
  elseif p=='tabs' then
   add(t.pin and 'Открепить вкладку' or 'Закрепить вкладку','pin')
   add('Группа вкладки','group',(t.group or 0)>0 and tostring(t.group) or 'Нет')
   if state.persistent then option('Восстанавливать сеанс','restore')
   else add('Сеанс не сохраняется в приватном режиме') end
   option('Вкладки','tabsBelow',o.tabsBelow and 'Под адресом' or 'Над адресом')
   option('Компактно без курсора','compact')
   add('Масштаб','zoom',(st.zoom or 100)..'%')
   add('Сбросить масштаб','zoom_reset','100%')
   add('Прокрутка','speed',state.speed..'%')
  elseif p=='perf' then
   add('Процессы браузера',nil,(st.cpu or 0)..'% CPU')
   add('Оперативная память',nil,(st.ram or 0)..' МБ')
   add('Анимации JS',nil,(st.perf_fps or 0)>0 and st.perf_fps..' FPS' or 'Без лимита')
   option('Экономия ресурсов','eco')
   option('Адаптация к FPS игры','auto')
   option('Лимит анимаций JS','fpslimit',o.fpslimit>0 and o.fpslimit..' FPS' or 'Авто')
   option('Цель по памяти','memorymb',o.memorymb>0 and o.memorymb..' МБ' or 'Выкл.')
   add(st.perf_pressure and 'Экономия из-за расхода памяти' or state.lowfps and 'В игре низкий FPS' or 'Фоновые анимации замедляются')
  elseif p=='data' then
   add(st.incognito and 'Инкогнито' or state.persistent and 'Обычный профиль' or 'Приватный профиль')
   if st.incognito then add('Эта вкладка не сохраняется в сеансе')
   elseif env.keep_cookies() then sub(state.persistent and 'Перейти в приватный режим' or 'Вернуться в обычный режим','privacy')
   else add('Сохранение cookies отключено в хелпере') end
   sub('Разрешения сайта','rights')
   add('Очистить историю','ask','>','history')
   add('Удалить cookies','ask','>','cookies')
   add('Очистить кэш','ask','>','cache')
  elseif p=='rights' then
   local origin=st.origin or ''
   if origin=='' then add('Сайт не выбран') end
   local span=math.max(12,math.floor((panel_width(state.overlay_rect)-38)/16))
   for i=1,#origin,span do add(origin:sub(i,i+span-1)) end
   if (st.origin or ''):match('^https://') then
    add('Только до закрытия браузера')
    for i,label in ipairs({'Камера','Микрофон','Геолокация','Уведомления','Чтение буфера','Автозапуск медиа'}) do
     add(label,'right',(st.rights or ''):sub(i,i)=='1' and 'Разрешено' or 'Запрещено',i)
    end
   else add('Разрешения доступны только для HTTPS') end
  elseif p=='confirm' then
   add(({history='Удалить историю и позиции видео?',cookies='Удалить cookies и выйти с сайтов?',cache='Удалить файлы кэша?'})[state.clean_kind])
   add('Удалить','clean','',state.clean_kind);sub('Отмена','data')
  elseif p=='privacy' then
   add('Открытые вкладки будут закрыты.')
   add('Перезапустить браузер','restart');sub('Отмена','data')
  elseif p=='history' or p=='stars' then
   if p=='history' then add('Очистить историю','ask','>','history') end
   for _,it in ipairs(library[p]) do add(it.title~='' and it.title or it.url,'navigate',it.url) end
   if #library[p]==0 then add('Пока пусто') end
  end
  return rows
 end
 local function page_top()
  return (state.mini or state.status.fullscreen) and L.title or L.content+L.tabs
 end
 local function plus_geometry(r)
  local tabs,_,anchor=tab_layout(r.w)
  local width=math.min(358,r.w-12)
  local top=(o.tabsBelow and L.content or L.title)+L.tabs-4
  return math.min(anchor,r.w-width-6),top,width,anchor,#tabs
 end
 local function plus_hit(x,y)
  if state.mini or state.status.fullscreen or state.compact then return false end
  local _,bottom,_,anchor,n=plus_geometry(state.overlay_rect)
  return n>0 and n<max_tabs and x>=anchor and x<anchor+26 and y>=bottom-L.tabs+6 and y<bottom
 end
 local function dots_geometry(r)
  return math.max(0,r.w-238),L.title,132
 end
 local function panel_geometry(r,count)
  local width=panel_width(r)
  local cap=math.max(2,math.min(count,12,math.floor((r.h-L.title-L.grip-18)/30)))
  return r.w-width,L.title,width,cap,8+cap*30
 end
 local function shorten(label,width)
  if imgui.CalcTextSize(label).x<=width then return label end
  if width<imgui.CalcTextSize('...').x then return '' end
  local lo,hi=0,#label
  local function prefix(n)
   while n>0 and label:byte(n+1) and label:byte(n+1)>=128 and label:byte(n+1)<192 do n=n-1 end
   return label:sub(1,n)..'...'
  end
  while lo<hi do
   local mid=math.floor((lo+hi+1)/2)
   if imgui.CalcTextSize(prefix(mid)).x<=width then lo=mid else hi=mid-1 end
  end
  return prefix(lo)
 end
 local function menu_ui(dl,r,x,y,c,press,wheel)
  if not state.panel then return end
  local top=page_top()
  if state.panel=='menu' then
   local left,top,h=dots_geometry(r)
   local width=r.w-left
   local function pt(a,b)return imgui.ImVec2(r.x+left+a,r.y+top+b) end
   local saved=false
   for _,it in ipairs(library.stars) do if it.url==state.status.url then saved=true;break end end
   if dl then
    fill(dl,pt(0,0),pt(width,h),c.tab,7)
    dl:AddLine(pt(9,96),pt(width-9,96),c.line,1)
   end
   for n,item in ipairs({{saved and 'Удалить из избранного' or 'В избранное','star'},{'Избранное','stars'},{'История','history'},{'Настройки','panel','settings'}}) do
    local yy=3+(n-1)*30+(n==4 and 6 or 0)
    local over=x>=left and x<r.w and y>=top+yy and y<top+yy+30
    if press and over then action(item[2],item[3]);return true end
    if dl then
     if over then fill(dl,pt(4,yy),pt(width-4,yy+29),c.hover,5) end
     dl:AddText(pt(13,yy+6),item[2]=='history' and state.status.incognito and c.muted or c.text,u8(item[1]))
    end
   end
   if press then panel(nil) end
   return true
  end
  if state.panel=='plus' then
   local left,top,width=plus_geometry(r)
   local function pt(a,b)return imgui.ImVec2(r.x+left+a,r.y+top+b) end
   if dl then
    fill(dl,pt(0,3),pt(width,107),c.tab,9)
    dl:AddLine(pt(10,69),pt(width-10,69),c.line,1)
   end
   for n,item in ipairs({{'Новая вкладка','Ctrl+N','tab_new'},{'Новая вкладка инкогнито','Ctrl+Shift+N','tab_private'},{'Открыть закрытую вкладку','Ctrl+Shift+T','tab_reopen'}}) do
    local yy=7+(n-1)*30+(n==3 and 6 or 0)
    local over=x>=left+4 and x<left+width-4 and y>=top+yy and y<top+yy+30
    if press and over then action(item[3]);return true end
    if dl then
     if over then fill(dl,pt(4,yy),pt(width-4,yy+29),c.hover,5) end
     dl:AddText(pt(13,yy+6),c.text,u8(item[1]))
     if width>=338 then dl:AddText(pt(width-14-imgui.CalcTextSize(item[2]).x,yy+6),c.muted,item[2]) end
    end
   end
   if press then panel(nil) end
   return true
  end
  local rows=panel_rows()
  local left,top,width,cap,height=panel_geometry(r,#rows)
  x=x-left
  local inside=x>=0 and x<width and y>=top and y<top+height
  if press and not inside then panel(nil);return true end
  if wheel and not inside then return true end
  local last=math.max(0,#rows-cap)
  state.offset=math.min(last,math.max(0,state.offset+(wheel or 0)))
  local function pos(a,b)return imgui.ImVec2(r.x+left+a,r.y+b) end
  if dl then fill(dl,pos(0,top),pos(width,top+height),c.main,7) end
  for i=1,math.min(cap,#rows-state.offset) do
   local row=rows[i==1 and 1 or i+state.offset];local key=row[2]
   local step=({volume=5,speed=25,opacity=-5,zoom=1})[key]
   local adjustable=step~=nil
   local yy=top+4+(i-1)*30
   local over=x>=6 and x<width-6 and y>=yy and y<yy+29
   if press and over then
    if adjustable then
     if x>=width-44 then action(key,step)
     elseif x>=width-142 and x<width-100 then action(key,-step) end
    elseif key=='menu' then panel('menu')
    elseif key=='navigate' then action('navigate',row[3])
    elseif key~='none' then action(key,row[4]) end
    return true
   end
   if dl then
    fill(dl,pos(6,yy),pos(width-6,yy+28),over and c.hover or c.tab,5)
    local suffix=key~='navigate' and u8(row[3] or '') or ''
    local endx=adjustable and width-145 or width-20-imgui.CalcTextSize(suffix).x
    dl:PushClipRect(pos(12,yy),pos(endx,yy+28),true)
    local title=key=='navigate' and row[1] or u8(row[1])
    dl:AddText(pos(15,yy+6),c.text,shorten(title,endx-18))
    dl:PopClipRect()
    if adjustable then
     dl:AddText(pos(width-125,yy+6),c.accent,'-');dl:AddText(pos(width-30,yy+6),c.accent,'+')
     dl:AddText(pos(width-91,yy+6),c.text,suffix)
    elseif suffix~='' then dl:AddText(pos(endx+6,yy+6),c.muted,suffix) end
   end
  end
  if dl and last>0 then
   local h=height-38
   local y0=top+34
   dl:AddRectFilled(pos(width-5,y0+h*state.offset/(#rows-1)),pos(width-2,y0+h*(state.offset+cap-1)/(#rows-1)),c.accent,2)
  end
  return true
 end
 local function draw_tabs(dl,r,mouse_x,mouse_y,c)
  local tabs,tab_width,add_x=tab_layout(r.w)
  local shift=o.tabsBelow and (L.content-L.title) or 0
  local function pos(x,y) return imgui.ImVec2(r.x+x,r.y+y+shift) end
  local x_mouse,y_mouse=(mouse_x or -1)-r.x,(mouse_y or -1)-r.y-shift
  local top,bottom=L.title+2,L.title+L.tabs-4
  dl:AddRectFilled(pos(0,L.title),pos(r.w,L.title+L.tabs),c.main)
  for index,tab in ipairs(tabs) do
   local x=8+(index-1)*(tab_width+4)
   local hover=y_mouse>=top and y_mouse<bottom and x_mouse>=x and x_mouse<x+tab_width
   fill(dl,pos(x,top),pos(x+tab_width,bottom),tab.id==state.status.active_tab and c.bg or hover and c.hover or c.tab,6)
   if tab.id==state.status.active_tab then dl:AddRectFilled(pos(x+6,bottom-2),pos(x+tab_width-6,bottom),c.accent,1) end
   if tab.loading then
    local offset=(os.clock()*120)%(tab_width-24)
    dl:AddRectFilled(pos(x+offset,top),pos(x+offset+24,top+2),c.accent,1)
   end
   if state.drag_index==index-1 then dl:AddRectFilled(pos(x,top),pos(x+3,bottom),c.accent,1) end
   local title=type(tab.title)=='string' and tab.title or u8'Новая вкладка'
   dl:PushClipRect(pos(x+7,top),pos(x+tab_width-24,bottom),true)
   local start=x+8
   local pic=icon(tab)
   if pic and tab_width>=84 then dl:AddImage(pic,pos(start,top+6),pos(start+14,top+20),imgui.ImVec2(0,0),imgui.ImVec2(1,1),0xFFFFFFFF);start=start+19 end
   if (tab.group or 0)>0 then
    dl:AddRectFilled(pos(start,top+5),pos(start+3,bottom-5),({c.accent,0xFF57BF64,0xFF39B7FD})[tab.group] or c.accent,1)
    start=start+6
   end
   if tab.sound and not tab.muted then
    for i=0,2 do local h=i==1 and 6 or 3;dl:AddRectFilled(pos(start+i*4,top+13-h),pos(start+i*4+2,top+13+h),c.accent,1) end
    start=start+15
   end
   if tab.incognito then title=u8'[Инкогнито] '..title end
   if tab.sleeping then title='Z '..title end
   if tab.muted then title=u8'[без звука] '..title end
   dl:AddText(pos(start,(top+bottom-imgui.GetFontSize())/2),c.text,title)
   dl:PopClipRect()
   local cx,cy=x+tab_width-12,(top+bottom)/2
   local ink=hover and x_mouse>=x+tab_width-23 and c.danger or c.muted
   if tab.pin then
    dl:AddRectFilled(pos(cx-3,cy-5),pos(cx+3,cy+1),c.accent,1)
    dl:AddLine(pos(cx,cy),pos(cx,cy+5),c.accent,1.5)
   else
    dl:AddLine(pos(cx-3,cy-3),pos(cx+3,cy+3),ink,1.5)
    dl:AddLine(pos(cx+3,cy-3),pos(cx-3,cy+3),ink,1.5)
   end
  end
  if #tabs>0 and #tabs<max_tabs then
   fill(dl,pos(add_x,top),pos(add_x+26,bottom),x_mouse>=add_x and x_mouse<add_x+26 and y_mouse>=top and y_mouse<bottom and c.hover or c.tab,6)
   local cx,cy=add_x+13,(top+bottom)*0.5
   dl:AddLine(pos(cx-3,cy),pos(cx+3,cy),c.text,1.2)
   dl:AddLine(pos(cx,cy-3),pos(cx,cy+3),c.text,1.2)
  end
 end
 local function tab_click(x,y,width)
  if y<L.title+2 or y>=L.title+L.tabs-4 then return end
  local tabs,tab_width,add_x=tab_layout(width)
  for index,tab in ipairs(tabs) do
   local left=8+(index-1)*(tab_width+4)
   if x>=left and x<left+tab_width then
    state.address_edit=false
    command(not tab.pin and x>=left+tab_width-23 and 'tab_close' or 'tab_select',tostring(tab.id))
    return
   end
  end
  if #tabs>0 and #tabs<max_tabs and x>=add_x and x<add_x+26 then
   state.address_edit=false
   panel(nil);command('tab_new')
  end
 end
 local function reset_input_queue()
  state.pending_move=nil
  state.input_wait_at=nil
 end
 local function input_failed()
  reset_input_queue()
  for i=#state.queue,1,-1 do
   if state.queue[i].action=='pointer' then table.remove(state.queue,i) end
  end
  if env.input_failed then env.input_failed() end
 end
 local clipped
 pcall(ffi.cdef,[[
  void* __stdcall FindWindowExA(void*,void*,const char*,const char*);
  void* __stdcall GetParent(void*);
  int __stdcall SetWindowRgn(void*,void*,int);
  void* __stdcall CreateRectRgn(int,int,int,int);
  int __stdcall DeleteObject(void*);
 ]])
 local function owned(hwnd,owner)
  local process=ffi.new('unsigned long[1]')
  return tonumber(ffi.cast('intptr_t',user.GetParent(hwnd)))==state.parent
    and user.GetWindowThreadProcessId(ffi.cast('unsigned long',hwnd),process)~=0 and tonumber(process[0])==owner
 end
 local function clip()
  local owner=tonumber(state.status.pid)
  if not owner or owner==pid or not state.status.embedded or not state.status.window_visible then return end
  local parent=ffi.cast('void*',state.parent)
  local child=nil
  for index=1,128 do
   child=user.FindWindowExA(parent,child,nil,nil)
   if child==nil then return end
   if owned(child,owner) then
    local gdi=ffi.load('gdi32')
    local empty=gdi.CreateRectRgn(0,0,0,0)
    if empty==nil then return end
    if user.SetWindowRgn(child,empty,1)==0 then gdi.DeleteObject(empty);return end
    clipped={hwnd=child,pid=owner}
    return
   end
  end
 end
 local function restore_region()
  if not clipped then return true end
  if owned(clipped.hwnd,clipped.pid) and user.SetWindowRgn(clipped.hwnd,nil,1)==0 then return false end
  clipped=nil
  return true
 end
 -- The installed host publishes JSON atomically. Listen for directory changes;
 -- retain a bounded fallback for unsupported filesystems and missed notifications.
 local watch,lastCheck
 pcall(ffi.cdef,[[
  void* __stdcall FindFirstChangeNotificationA(const char*,int,unsigned long);
  int __stdcall FindNextChangeNotification(void*);
  int __stdcall FindCloseChangeNotification(void*);
  unsigned long __stdcall WaitForSingleObject(void*,unsigned long);
 ]])
 local function unwatch()
  if watch then kernel.FindCloseChangeNotification(watch);watch=nil end
 end
 local function watch_status()
  unwatch()
  lastCheck=-10
  if not kernel.FindFirstChangeNotificationA then return end
  local h=kernel.FindFirstChangeNotificationA(env.private_root,0,17)
  if h~=nil and h~=ffi.cast('void*',-1) then watch=h end
 end
 local function changed(now)
  if not watch then return true end
  local rc=kernel.WaitForSingleObject(watch,0)
  if rc==0 then
   if kernel.FindNextChangeNotification(watch)==0 then unwatch() end
  elseif rc~=258 then unwatch()
  elseif now-lastCheck<1 then return false end
  lastCheck=now
  return true
 end
 local function emit(kind,value)
  if env.on_event then env.on_event(kind,value,state) end
 end
 local function changes(old,new)
  if old.url~=new.url then emit('address',new.url) end
  if old.code~=new.code then
   emit('status',new.code)
   if new.code=='ready' then emit('loaded',new.url)
   elseif new.code and (new.code:find('error',1,true) or new.code=='blocked_url' or new.code=='process_failed') then emit('error',new.code) end
  end
  for _,key in ipairs({'window_visible','fullscreen','focused','interactive','active_tab'}) do
   if old[key]~=new[key] then emit(key,new[key]) end
  end
  local function missing(tabs,other,event)
   if type(tabs)~='table' then return end
   for _,tab in ipairs(tabs) do
    local found=false
    if type(other)=='table' then
     for _,v in ipairs(other) do if v.id==tab.id then found=true;break end end
    end
    if not found then emit(event,tab.id) end
   end
  end
  missing(old.tabs,new.tabs,'tab_closed')
  missing(new.tabs,old.tabs,'tab_opened')
 end
 local function minimize(value)
  if not state.started or state.mode=='external' or state.minimized==value then return end
  if value and (state.interactive or state.direct_seq) then command('game_input') end
  if value and env.background and env.background() then
   pcall(clip)
  elseif not value and not restore_region() then
   state.message='Не удалось развернуть окно. Повторите попытку.'
   return
  end
  state.background_active=clipped~=nil
  state.transition_at=os.clock()
  state.minimized=value;state.wake=true;state.pending_move=nil
  emit('minimized',value)
 end
 local function direct(value)
  if not state.started or state.mode=='external' then return false end
  if value and (state.interactive or state.direct_seq or state.minimized or state.stalled or not state.status.window_visible) then return false end
  if not command(value and 'toggle_input' or 'game_input') then return false end
  state.direct_seq=state.seq;state.direct_target=value;state.direct_at=os.clock();state.wake=true
  return true
 end
 start=function(mode)
  mode=mode or state.mode
  if state.pending_mode and not state.started then return end
  if state.started then
   if mode==state.mode then return end
   local url=state.status.url
   close('mode_switch');state.pending_mode=mode;state.pending_url=url;state.reopen_at=os.clock()+1
   state.message='Переключаем режим браузера...';return
  end
  if not deps() then state.message='Сначала скачайте необходимые файлы.';return end
  local parent=ffi.C.GetActiveWindow();local owner=ffi.new('unsigned long[1]')
  if parent==0 or user.GetWindowThreadProcessId(parent,owner)==0 or tonumber(owner[0])~=pid then state.message='Откройте браузер из активного окна игры.';return end
  pipeFailed=false;load_library()
  state.status_seen=false;state.heartbeat=nil;state.last_status_at=nil;state.stalled=false;state.last_error=nil
  state.sent=nil;state.transmitted=0;state.write_failed_at=nil;state.dismiss_after_seq=nil
  state.input_suspended=false;state.address_error=nil;state.address_focus=false
  reset_input_queue();state.input_ack=0;state.parent=tonumber(parent);state.queue={};state.seq=0;state.status={};state.message='Запускаем браузер...'
  os.remove(path('status.json'));os.remove(path('host-error.json'))
  if not write('control.json',{parent_pid=pid,visible=false,x=20,y=40,w=800,h=500,commands={}}) then
   state.message='Не удалось создать файл связи с браузером.'
   return
  end
  local cookie_mode=state.persistent and 'keep-cookies' or 'private'
  if launch('--host '..state.parent..' '..pid..' '..mode..' '..cookie_mode,mode=='external' and 1 or 0) then state.mode=mode;state.started=true;state.started_at=os.clock();state.last_write=-10 end
  if state.started then state.minimized=false;state.direct_seq=nil;pcall(watch_status) end
 end
 close=function(reason)
  unwatch()
  state.minimized=false;state.direct_seq=nil
  if state.started then emit('closed',reason) end
  if clipped then pcall(restore_region);clipped=nil end;state.background_active=false
  if state.started and reason~='host_closed' then
   if not write('control.json',{parent_pid=pid,close=true,close_reason=reason or 'user',visible=false,commands={}}) then
    print('[SH Browser] Не удалось передать команду закрытия.')
   end
  end
  unplug()
  if state.saved_rect then state.overlay_rect=state.saved_rect end
  state.mini=false;state.saved_rect=nil;state.panel=nil;state.drag_index=nil
  state.cinema=false;state.frameless=false;state.compact=false;state.feedback=nil;state.transition_at=nil
  if not state.persistent then library.history={} end
  for id in pairs(library.icons) do forget_icon(id) end
  state.pending_url=nil;state.address_focus=false;state.web_keyboard=false;state.web_surrogate=nil
  state.pointer_drag=nil;state.web_mouse_down=false;state.last_web_press=nil
  state.address_error=nil;state.sent=nil
  reset_input_queue();state.started=false;state.interactive=false;state.address_edit=false;state.queue={};state.status={};state.pending_mode=nil;state.dismiss_after_seq=nil;state.message='Браузер закрыт.'
  if reason=='unload' and state.forum_texture then pcall(imgui.ReleaseTexture,state.forum_texture);state.forum_texture=nil end
  if reason=='unload' and state.alice_texture then pcall(imgui.ReleaseTexture,state.alice_texture);state.alice_texture=nil end
  if reason=='unload' and state.weather_texture then pcall(imgui.ReleaseTexture,state.weather_texture);state.weather_texture=nil end
  if reason=='unload' and state.youtube_texture then pcall(imgui.ReleaseTexture,state.youtube_texture);state.youtube_texture=nil end
 end
 local function install()
    if state.installing or state.started then return end
  os.remove(path('install.cancel'));os.remove(path('install-status.json'))
   if launch('--install') then state.installing=true;state.install_kind='libraries';state.install_at=os.clock();state.message='Скачиваем необходимые файлы с GitHub StateHelper...';state.install_state=nil end
 end
 local function download_runtime()
  if state.installing then return end
  os.remove(path('install.cancel'));os.remove(path('install-status.json'))
  if launch('--download-runtime') then state.installing=true;state.install_kind='runtime';state.install_at=os.clock();state.message='Скачиваем установщик WebView2 GitHub StateHelper...';state.install_state=nil end
 end
 local function chrome_press(x,y)
  local rect=state.overlay_rect
  if not rect or not state.started or state.mode=='external' then return end
  local tab_height=type(state.status.tabs)=='table' and L.tabs or 0
  state.wake=true
  state.web_keyboard=false;state.web_surrogate=nil
  state.address_error=nil
  local lx,ly=x-rect.x,y-rect.y
  if o.tabsBelow and tab_height>0 and ly>=L.title and ly<L.content+tab_height then
   ly=ly>=L.content and ly-(L.content-L.title) or ly+tab_height
  end
  if lx>=0 and lx<rect.w and ly>=0 and ly<rect.h then
   if ly<L.title and lx>=rect.w-L.close then close('close_button');return
   elseif not state.mini and not state.status.fullscreen and tab_height>0 and ly>=L.title and ly<L.title+L.tabs then tab_click(lx,ly,rect.w)
   elseif not state.mini and not state.status.fullscreen and ly>=L.title+tab_height and ly<L.content+tab_height then
    if lx>=L.back and lx<L.back+L.button and state.status.can_back then state.address_edit=false;command('back')
    elseif lx>=L.forward and lx<L.forward+L.button and state.status.can_forward then state.address_edit=false;command('forward')
    elseif lx>=L.reload and lx<L.reload+L.button then state.address_edit=false;command('reload')
    elseif lx>=rect.w-L.go then submit_address(state.address_edit and state.address_text or state.status.url or '')
    elseif lx>=L.address and lx<rect.w-L.right and not state.address_edit then
     state.address_edit=true;state.address_focus=true;state.address_text=state.status.url or ''
     if type(env.begin_address_edit)=='function' then env.begin_address_edit() end
    end
   elseif ly<L.title then state.pointer_drag={x=x,y=y,rx=rect.x,ry=rect.y,w=rect.w,h=rect.h,resize=false}
   elseif ly>=rect.h-L.grip then state.pointer_drag={x=x,y=y,rx=rect.x,ry=rect.y,w=rect.w,h=rect.h,resize=true} end
  end
 end
 local function poll(visible)
  local now=os.clock()
  if visible and not state.panel_open then
   if not load_sites() then state.message=sites_error elseif state.message==sites_error then state.message='' end
  end
  state.panel_open=visible
  if not state.started and not state.installing and not state.pending_mode then return end
  local interval=0.15
  if state.direct_seq or state.pending_move or #state.queue>0 or state.pointer_drag or state.web_mouse_down then interval=.025
  elseif state.installing or state.pending_mode or not state.status.ready or state.status.code=='loading' then interval=.05
  elseif state.mode~='external' and not state.status.window_visible then
   if state.sent and not state.sent.visible then interval=.5
   elseif state.sent and now-(state.show_requested_at or -10)<1 then interval=.025 end
  end
  if pipe and state.sent and state.sent.chat_mouse then interval=math.min(interval,.032) end
  if not state.wake and now-state.last_poll<interval then return end
  state.wake=false
  state.last_poll=now
  if state.pending_mode and now>=state.reopen_at then
   local mode,url=state.pending_mode,state.pending_url;state.pending_mode=nil;state.pending_url=nil
   start(mode);if state.started and url then command(first_action(),url);if state.mode=='external' then command('focus') end;state.dismiss_after_seq=state.seq end
  end
  if state.installing then
   local result=read('install-status.json')
   if result then
    state.install_state=result
    if result.state=='ready' then
     for k in pairs(retry) do retry[k]=nil end;state.installing=false;state.setup=false;state.message='Файлы скачаны.'
     if state.requested_url then local url=state.requested_url;state.requested_url=nil;open_site(url) end
    elseif result.state=='runtime_ready' then state.installing=false;state.runtime_downloaded=true;state.message='Установщик скачан. Установка Runtime запускается отдельной кнопкой.'
    elseif result.state=='error' then state.installing=false;state.message='Ошибка скачивания: '..tostring(result.code or '')..'. Можно повторить.'
    elseif result.state=='cancelled' then state.installing=false;state.message='Скачивание отменено.' end
   end
   if now-state.install_at>210 then state.installing=false;state.message='Скачивание не завершилось вовремя. Можно повторить.' end
  end
  if not state.started then return end
  local result
  if pipe then
   result=receive()
   if pipe and now-(state.last_status_at or now)>3 then unplug();state.sent=nil end
  elseif changed(now) then result=read('status.json') end
  if result and tonumber(result.parent_pid)==pid and (not result.mode or result.mode==state.mode)
     and (tonumber(result.ack) or 0)<=state.transmitted and (tonumber(result.ack) or 0)>=state.input_ack then
   if result.code=='closed' then
    local retry=result.close_reason=='browser_failed' and state.mode~='external' and now-(state.recovered_at or -100)>60
    local url=state.status.url;close('host_closed')
    if retry then state.recovered_at=now;state.pending_url=url;state.pending_mode='embedded';state.reopen_at=now+2 end
    return
   end
   if result.ready and state.message=='Запускаем браузер...' then state.message='' end
   if type(result.url)~='string' then result.url='' end
   if type(result.code)~='string' then result.code=nil end
   if type(result.tabs)=='table' then
    for index,item in ipairs(result.tabs) do
     if index>max_tabs or type(item)~='table' or not item.id then result.tabs=nil;break end
    end
   end
   if result.pipe then pcall(connect,result) end
   state.status_seen=true
   if state.heartbeat~=result.updated_at or state.last_status_at==nil then
    state.heartbeat=result.updated_at;state.last_status_at=now
   end
   if result.code~=state.last_error then
    state.last_error=result.code
    if result.code and (result.code:find('error',1,true) or result.code=='process_failed') then
     print('[SH Browser] WebView2: '..result.code..', ack='..tostring(result.ack))
    end
   end
   local previous=state.status
   state.status=result
   sync_features(previous,result)
   state.interactive=state.mode~='external' and result.interactive==true
   changes(previous,result)
   if state.direct_seq and (tonumber(result.ack) or 0)>=state.direct_seq then
    state.direct_seq=nil
    if state.direct_target and not state.interactive then emit('error','direct_unavailable') end
   end
   if not state.overlay_rect and state.mode~='external' and tonumber(result.overlay_w) and tonumber(result.overlay_w)>100 and tonumber(result.overlay_h) and tonumber(result.overlay_h)>100 then state.overlay_rect={x=tonumber(result.overlay_x)or 20,y=tonumber(result.overlay_y)or 40,w=tonumber(result.overlay_w),h=tonumber(result.overlay_h)} end
   if result.code=='runtime_missing' then state.setup=true end
   if state.dismiss_after_seq and (tonumber(result.ack) or 0)>=state.dismiss_after_seq and
       (result.code=='command_error' or result.code=='blocked_url' or result.code=='control_error') then state.dismiss_after_seq=nil end
   if state.dismiss_after_seq and result.ready and (state.mode~='external' or result.window_visible~=false) and (tonumber(result.ack) or 0)>=state.dismiss_after_seq and result.code~='command_error' and result.code~='blocked_url' and result.code~='control_error' then
    state.dismiss_after_seq=nil
    if type(env.hide_main)=='function' then env.hide_main() end
   end
   local ack=tonumber(result.ack) or 0
   local advanced=ack>state.input_ack
   if state.input_wait_at and advanced then state.input_wait_at=now end
   state.input_ack=ack
   while #state.queue>0 and state.queue[1].seq<=ack do table.remove(state.queue,1) end
   local has_input=false
   for _,entry in ipairs(state.queue) do if entry.action=='pointer' then has_input=true;break end end
   if state.input_wait_at and advanced and result.code=='input_error' then input_failed()
   elseif not has_input then state.input_wait_at=nil end
  end
  local failure
  if not state.status_seen or now-(state.last_status_at or now)>2 then failure=read('host-error.json') end
  if failure then close('host_closed');state.message='Браузер не запущен: '..tostring(failure.code or 'ошибка');if failure.code=='dependencies_invalid' then state.setup=true end;return end
  if not state.status_seen and now-state.started_at>60 then
   if state.mode~='external' then print('[SH Browser] Host timeout');close('startup_timeout');state.message='Браузер не ответил. Попробуйте открыть его снова.';return end
   state.status.code='connection_wait'
  end
  local stalled=state.status_seen and now-(state.last_status_at or now)>5
  if stalled and not state.stalled then print('[SH Browser] No heartbeat for 5s; input paused') end
  state.stalled=stalled
  if state.status.rich and stalled and now-state.last_status_at>12 and state.mode~='external' and not state.minimized and now-(state.recovered_at or -100)>60 then
   local url=state.status.url;close('watchdog');state.recovered_at=now;state.pending_mode='embedded';state.pending_url=url;state.reopen_at=now+2;return
  end
  if state.status_seen and now-(state.last_status_at or now)>30 then
   if state.mode~='external' then print('[SH Browser] Host timeout');close('stale_status');state.message='Браузер перестал отвечать. Можно открыть его снова.';return end
   state.status.code='connection_wait'
  end
  if state.input_wait_at and now-state.input_wait_at>=4 then
   print('[SH Browser] Input timeout, pending: '..#state.queue)
   input_failed()
  end
  if clipped and env.background and not env.background() and restore_region() then state.background_active=false end
  if state.direct_seq and now-state.direct_at>3 then
   state.direct_seq=nil;command('game_input');emit('error','direct_timeout')
  end
  local context=type(env.game_context)=='function' and env.game_context() or {blocked=false,width=1280,height=800}
  if state.status.fullscreen or context.input_blocked then state.address_edit=false end
  if context.input_blocked then
   if state.interactive and not state.input_suspended then command('game_input') end
   state.input_suspended=true
  else state.input_suspended=false end
  if state.mode~='external' and (state.minimized or state.interactive or state.direct_seq) then
   context.chat_mouse=false;context.mouse_down=false
  end
  local show=state.mode~='external' and not context.blocked and (not state.minimized or clipped~=nil)
  local width,height=context.width or 1280,context.height or 800
  state.screen_w,state.screen_h=width,height
  if state.overlay_rect==nil and state.status.ready and state.mode=='embedded' and state.status.pc2 then
   state.overlay_rect={x=math.max(8,width-816),y=40,w=math.min(800,width-24),h=math.min(500,height-64)}
  end
  local rect=state.overlay_rect or {x=math.max(8,width-816),y=40,w=math.min(800,width-24),h=math.min(500,height-64)}
  if width<1 or height<1 then return end
  rect.w=math.min(width,math.max(state.mini and 280 or 480,rect.w))
  rect.h=math.min(height,math.max(state.mini and 190 or 280,rect.h))
  rect.x=math.max(0,math.min(width-rect.w,rect.x))
  rect.y=math.max(0,math.min(height-rect.h,rect.y))
  if (not show or not context.chat_mouse) and state.panel then panel(nil) end
  if not show or not context.chat_mouse then state.pointer_drag=nil;state.drag_index=nil end
  if not show or not context.chat_mouse then
   state.pending_move=nil
  elseif state.pending_move and #state.queue==0 then
   command('pointer',state.pending_move)
   state.pending_move=nil
   state.input_wait_at=state.input_wait_at or now
  end
  -- Keep the host alive without replacing an identical control file every poll.
  local mouse=show and context.chat_mouse==true
  local mx,my,down=mouse and context.mouse_x or 0,mouse and context.mouse_y or 0,mouse and context.mouse_down==true
  local prev=state.sent
  local minimal=state.status.pc2 and not mouse and not state.interactive and not state.panel and not state.stalled
  state.frameless=not not (minimal and state.mini and (o.hide or state.cinema))
  state.compact=not not (minimal and not state.mini and not state.status.fullscreen and o.compact)
  if not o.auto then state.lowfps=false
  elseif not state.fps_at or now-state.fps_at>.5 then
   state.fps_at=now
   local fps=tonumber(context.game_fps)
   if fps and fps>0 then state.lowfps=fps<(state.lowfps and 48 or 38) end
  end
  local popup_x,popup_h=0,0
  if state.panel=='plus' then
   local left,top=plus_geometry(rect)
   popup_x,popup_h=left,top+107-page_top()
  elseif state.panel=='menu' then
   local left,top,h=dots_geometry(rect)
   popup_x,popup_h=left,top+h-page_top()
  elseif state.panel then
   local left,top,_,_,height=panel_geometry(rect,#panel_rows())
   popup_x,popup_h=left,math.max(0,top+height-page_top())
  end
  if prev and prev.popup_x==popup_x and prev.popup_h==popup_h and now-state.last_write<1 and not state.write_failed_at and
     prev.theme==context.theme and prev.frameless==state.frameless and prev.compact==state.compact and prev.lowfps==(state.lowfps==true) and prev.minimized==(state.minimized==true) and
     prev.panel==(false) and prev.visible==show and prev.chat_mouse==mouse and prev.mouse_x==mx and prev.mouse_y==my and prev.mouse_down==down
     and prev.x==rect.x and prev.y==rect.y and prev.w==rect.w and prev.h==rect.h
     and state.sent_seq==state.seq and state.sent_count==#state.queue then return end
  local packet={theme=context.theme,frameless=state.frameless,compact=state.compact,opacity=o.opacity,
      lowfps=state.lowfps==true,minimized=state.minimized==true,eco=o.eco,fpslimit=o.fpslimit,memorymb=o.memorymb,
      popup_x=popup_x,popup_h=popup_h,panel=false,parent_pid=pid,visible=show,chat_mouse=mouse,mouse_x=mx,mouse_y=my,mouse_down=down,
      x=rect.x,y=rect.y,w=rect.w,h=rect.h,commands=state.queue}
  -- Send a bounded prefix; the host acknowledges commands by sequence number.
  if #state.queue>12 then
   packet.commands={}
   local bytes=0
   for _,item in ipairs(state.queue) do
    bytes=bytes+80+2*#(item.url or '')
    if bytes>60000 then break end
    packet.commands[#packet.commands+1]=item
   end
  end
  if write('control.json',packet) then
   local last=packet.commands[#packet.commands]
   if last then state.transmitted=last.seq end
   if show and (not prev or not prev.visible) then state.show_requested_at=now end
   state.last_write=now;state.sent=packet;state.sent_seq=state.seq;state.sent_count=#state.queue
   state.write_failed_at=nil
  else
   state.write_failed_at=state.write_failed_at or now
   if now-state.write_failed_at>=4 then
    close('control_error')
    state.message='Не удалось записать команды браузера. Проверьте доступ к папке.'
   end
  end
 end
 open_site=function(url)
  url=valid_url(url)
  if not url then state.message='Укажите корректный адрес сайта.';return end
  if not deps() then state.requested_url=url;state.setup=true;return end
  state.message=''
  local opened=state.started
  if state.started and state.mode=='external' and state.status.code=='connection_wait' then
   close('retry');state.pending_mode='external';state.reopen_at=os.clock()+1
   state.message='Повторный запуск браузера...'
  else start(state.mode) end
  if state.minimized then minimize(false) end
  if state.pending_mode then state.pending_url=url
  elseif state.started and command(opened and 'navigate' or first_action(),url) then
   if state.mode=='external' then command('focus') end
   state.dismiss_after_seq=state.seq
  end
 end
 submit_address=function(value)
  value=tostring(value or ''):match('^%s*(.-)%s*$')
  if value=='' then return end
  local url
  local domain=value:match('^([^:/?#]+)') or ''
  if value:find('://',1,true) or (not value:find('%s') and
      (domain:lower()=='localhost' or (domain:find('%.') and not domain:match('^%d+%.%d+$')))) then url=valid_url(value)
  else
   local encoded=value:gsub('[^A-Za-z0-9%-_%.~]',function(c)return string.format('%%%02X',string.byte(c))end)
   url=(state.search_engine=='google' and 'https://www.google.com/search?q=' or 'https://yandex.ru/search/?text=')..encoded
  end
  if not url or #url>2048 then
   state.message=(#value>2048 or (url and #url>2048)) and 'Слишком длинный запрос. Сократите текст.' or 'Укажите корректный адрес сайта.'
   if state.address_edit then state.address_error=state.message end
   return
  end
  state.address_error=nil;state.address_edit=false;open_site(url)
 end
 local labels={profile_error='Профиль недоступен. Закройте браузер и проверьте права и место в %LOCALAPPDATA%\\StateHelper\\Browser.',connection_wait='Ожидаем связь с окном браузера.',ready='',loading='Открываем сайт...',navigation_error='Не удалось загрузить страницу.',runtime_missing='Для браузера требуется WebView2 Runtime.',initialization_error='Не удалось открыть браузер.',blocked_url='Этот адрес не поддерживается.',download_blocked='Загрузка файлов с сайтов пока недоступна.',process_failed='Окно браузера можно открыть повторно.',command_error='Не удалось открыть сайт.',control_error='Нет связи с окном браузера.'}
 local site_changed='Плитка уже изменена в браузере. Откройте её заново.'
 local function find_original(original)
  if not original then return nil end
  for i=3,#state.sites do
   local site=state.sites[i]
   if site.name==original.name and site.url==original.url then return i end
  end
 end
 local function submit_site()
  local editor=state.editor
  if not load_sites() then state.edit_error=sites_error;return end
  local index=editor.original and find_original(editor.original)
  if editor.original and not index then state.edit_error=site_changed;return end
  local name=editor.name:match('^%s*(.-)%s*$')
  local url=valid_url(editor.url)
  if #name==0 or #name>96 or name:find('[%z\1-\31\127]') then state.edit_error='Введите короткое название сайта.';return end
  if not url then state.edit_error='Введите адрес сайта: например, https://example.com';return end
  if not editor.original and #state.sites>=32 then state.edit_error='Можно сохранить до 30 своих плиток.';return end
  local sites={};for i,site in ipairs(state.sites) do sites[i]=site end
  sites[index or (#sites+1)]={name=name,url=url,kind='custom'}
  if save_sites(sites) then state.editor=nil;state.edit_error=nil;state.message='' end
 end
 local function delete_site()
  if not load_sites() then state.edit_error=sites_error;return end
  local index=state.editor and find_original(state.editor.original)
  if not index then state.edit_error=site_changed;return end
  local sites={};for i,site in ipairs(state.sites) do if i~=index then sites[#sites+1]=site end end
  if save_sites(sites) then state.editor=nil;state.edit_error=nil;state.message='' end
 end
 local function texture(key,name)
  if state[key] or os.clock()<(retry[key] or 0) then return end
  retry[key]=os.clock()+5
  local file=env.images_root..'/'..name
  if doesFileExist(file) then
   local ok,value=pcall(imgui.CreateTextureFromFile,file)
   if ok and value then state[key]=value end
  end
 end
 local function tile(site,index,x,y,font,bold,add,compact)
  local w,h=148,compact and 52 or 96
  local cy=compact and 16 or 35
  local half=compact and 14 or 28
  imgui.SetCursorPos(imgui.ImVec2(x,y));local pos=imgui.GetCursorScreenPos()
  local clicked=imgui.InvisibleButton('##BrowserTile'..tostring(index),imgui.ImVec2(w,h))
  local hovered=imgui.IsItemHovered()
  local edit=not add and index>2 and imgui.IsItemClicked(1)
  local dl=imgui.GetWindowDrawList()
  local function point(a,b)return imgui.ImVec2(pos.x+a,pos.y+b)end
  local function color(r,g,b,a)return imgui.GetColorU32Vec4(imgui.ImVec4(r,g,b,a or 1))end
  local blue=color(0.29,0.40,1)
  local radius=compact and 13 or 20
  for pass=1,(hovered and 2 or 1) do
   local r=radius-(pass-1)
   dl:PathArcTo(point(w-radius,radius),r,-math.pi*.5,0,16)
   dl:PathArcTo(point(w-radius,h-radius),r,0,math.pi*.5,16)
   dl:PathArcTo(point(radius,h-radius),r,math.pi*.5,math.pi,16)
   dl:PathArcTo(point(radius,radius),r,math.pi,math.pi*1.5,16)
   if pass==1 then dl:PathFillConvex(add and blue or color(1,1,1))
   else dl:PathStroke(add and color(.70,.76,1) or blue,true,2) end
  end
  if add then
   dl:AddLine(point(w/2-10,cy),point(w/2+10,cy),color(1,1,1),3)
   dl:AddLine(point(w/2,cy-10),point(w/2,cy+10),color(1,1,1),3)
  elseif site.kind=='forum' then
   texture('forum_texture','forum-arizona-hq.png')
   if state.forum_texture then
    imgui.SetCursorPos(imgui.ImVec2(x+w/2-half,y+cy-half))
    imgui.Image(state.forum_texture,imgui.ImVec2(half*2,half*2),imgui.ImVec2(0,0),imgui.ImVec2(1,1))
   else
    dl:AddCircleFilled(point(w/2,cy),compact and 13 or 20,color(1,0.35,0.27),40)
    imgui.PushFont(bold[1]);local size=imgui.CalcTextSize('A')
    imgui.SetCursorPos(imgui.ImVec2(x+(w-size.x)/2,y+cy-size.y/2));imgui.TextColored(imgui.ImVec4(1,1,1,1),'A');imgui.PopFont()
   end
  elseif site.kind=='youtube' then
   texture('youtube_texture','youtube-hq.png')
   if state.youtube_texture then
    imgui.SetCursorPos(imgui.ImVec2(x+w/2-half,y+cy-half));imgui.Image(state.youtube_texture,imgui.ImVec2(half*2,half*2),imgui.ImVec2(0,0),imgui.ImVec2(1,1))
   else
   fill(dl,point(w/2-18,cy-12),point(w/2+18,cy+12),color(1,0,0),8,15)
   dl:AddTriangleFilled(point(w/2-4,cy-7),point(w/2-4,cy+7),point(w/2+8,cy),color(1,1,1))
   end
  else
   local palettes={{0.32,0.43,0.96},{0.55,0.35,0.88},{0.04,0.63,0.53},{0.91,0.46,0.14}}
   local shade=(site.kind=='forum' or site.kind=='yandex') and {1,0.35,0.27} or site.kind=='google' and {0.26,0.52,0.96} or palettes[(index-3)%#palettes+1]
   dl:AddCircleFilled(point(w/2,cy),compact and 13 or 20,color(shade[1],shade[2],shade[3]),40)
   local letter=site.kind=='forum' and 'A' or (site.name:match('^[%z\1-\127\194-\244][\128-\191]*') or '?')
   imgui.PushFont(bold[1]);local size=imgui.CalcTextSize(letter)
   imgui.SetCursorPos(imgui.ImVec2(x+(w-size.x)/2,y+cy-size.y/2));imgui.TextColored(imgui.ImVec4(1,1,1,1),letter);imgui.PopFont()
  end
  imgui.PushFont(compact and font[2] or font[3])
  local label=shorten(add and u8'Добавить плитку' or site.name,w-16)
  local size=imgui.CalcTextSize(label)
  imgui.SetCursorPos(imgui.ImVec2(x+(w-size.x)/2,y+(compact and 41-size.y/2 or 68)))
  imgui.TextColored(add and imgui.ImVec4(1,1,1,1) or imgui.ImVec4(0.12,0.12,0.14,1),label)
  imgui.PopFont()
  if clicked then
   if add then
    local address=state.query_buf and valid_url(ffi.string(state.query_buf)) or nil
    if address and not address:match('^https?://[^/%?#]+%.') and not address:match('^https?://localhost[:/]') then address=nil end
    state.editor={name='',url=address or valid_url(state.status.url) or ''}
    state.edit_error=nil
   else open_site(site.url) end
  elseif edit then state.editor={original={name=site.name,url=site.url},name=site.name,url=site.url};state.edit_error=nil end
 end
 local function draw_setup(font,bold)
  local runtime=state.status.code=='runtime_missing' or state.install_kind=='runtime'
  gui.Text(24,22,runtime and 'Компонент браузера' or 'Первое открытие браузера',bold[1])
  gui.Text(24,65,runtime and 'На компьютере не найден Microsoft Edge WebView2 Runtime.' or 'Для открытия сайтов нужны библиотеки Microsoft — около 9,4 МБ.',font[3])
  gui.Text(24,95,'Файлы сохраняются в State Helper/Browser. Загрузка — только по кнопке.',font[3])
  if state.installing then
   local progress=state.install_state
   local percent=progress and math.min(100,math.floor((tonumber(progress.received) or 0)/math.max(1,tonumber(progress.total) or 1)*100)) or 0
   gui.Text(24,150,'Загрузка: '..percent..'%. Проверяем целостность файлов.',font[3])
   if gui.Button(u8'Отменить загрузку',{24,195},{220,34}) then local file=io.open(path('install.cancel'),'wb');if file then file:write('cancel');file:close() end end
  elseif runtime then
   if not state.runtime_downloaded and gui.Button(u8'Скачать WebView2 Runtime',{24,150},{300,38}) then download_runtime() end
   if state.runtime_downloaded and gui.Button(u8'Установить WebView2 Runtime',{24,150},{320,38}) then close('runtime_install');launch('--run-runtime');state.setup=false;state.install_kind=nil;state.message='После установки нажмите на нужный сайт.' end
  elseif gui.Button(u8'Скачать необходимые файлы',{24,150},{325,38}) then install() end
  if not state.installing and gui.Button(u8'Вернуться к сайтам',{24,240},{220,30}) then state.setup=false;state.install_kind=nil end
  gui.Text(24,307,state.message,font[2])
 end
 local function draw_editor(cl,font,bold)
  local editor=state.editor
  local editing=editor.original~=nil
  gui.DrawBox({154,38},{532,276},cl.tab,cl.line,10,15)
  gui.Text(176,55,editing and 'Изменить плитку' or 'Добавить плитку',bold[1])
  gui.DrawLine({174,84},{666,84},cl.line)

  gui.Text(178,99,'Название',font[3])
  editor.name=gui.InputText({182,125},476,editor.name,u8'Название сайта##BrowserSite',128,u8'Например, форум')
  gui.Text(178,155,'Адрес сайта',font[3])
  local enter
  editor.url,enter=gui.InputText({182,181},476,editor.url,u8'Адрес сайта##BrowserSite',2049,u8'https://example.com')
  if state.edit_error then gui.fit(178,209,482,state.edit_error,font[3],cl.error,nil,16) end
  gui.DrawLine({174,238},{666,238},cl.line)

  local remove=editing and gui.Button(u8'Удалить',{176,257},{104,32})
  local cancel=gui.Button(u8'Отмена##BrowserSite',{391,257},{104,32})
  local save=gui.Button(u8'Сохранить плитку',{505,257},{159,32})
  if remove then delete_site()
  elseif cancel then state.editor=nil;state.edit_error=nil
  elseif save or enter then submit_site() end
 end
 local function draw_yandex_shortcuts(font,bold)
  local dl=imgui.GetWindowDrawList()
  imgui.SetCursorPos(imgui.ImVec2(0,0));local origin=imgui.GetCursorScreenPos()
  local group_offset=(840-(80*2+8))/2-380
  local function position(x,y)return imgui.ImVec2(x+group_offset,y+24)end
  local function point(x,y)return imgui.ImVec2(origin.x+x+group_offset,origin.y+y+24)end
  local function color(r,g,b,a)return imgui.GetColorU32Vec4(imgui.ImVec4(r,g,b,a or 1))end
  imgui.SetCursorPos(position(380,22));local alice=imgui.InvisibleButton('##BrowserAlice',imgui.ImVec2(80,80));local hovered=imgui.IsItemHovered()
  if hovered then fill(dl,point(380,22),point(460,102),color(0.16,0.16,0.19),14,15) end
   texture('alice_texture','alice-ai-transparent.png')
  if state.alice_texture then
   imgui.SetCursorPos(position(396,29));imgui.Image(state.alice_texture,imgui.ImVec2(48,48),imgui.ImVec2(0,0),imgui.ImVec2(1,1))
  else
   dl:AddCircleFilled(point(420,53),23,color(0.53,0.35,0.89),40)
   imgui.PushFont(bold[1]);imgui.SetCursorPos(position(408,44));imgui.TextColored(imgui.ImVec4(1,1,1,1),'AI');imgui.PopFont()
  end
  imgui.PushFont(font[3]);local size=imgui.CalcTextSize(u8'Алиса AI');imgui.SetCursorPos(position(420-size.x/2,81));imgui.TextColored(imgui.ImVec4(0.94,0.94,0.96,1),u8'Алиса AI');imgui.PopFont()
  if alice then open_site('https://alice.yandex.ru/?utm_source=yandex&utm_campaign=home_web&utm_medium=interface') end
  imgui.SetCursorPos(position(468,22));local weather=imgui.InvisibleButton('##BrowserWeather',imgui.ImVec2(80,80));local weather_hover=imgui.IsItemHovered()
  if weather_hover then fill(dl,point(468,22),point(548,102),color(0.16,0.16,0.19),14,15) end
   texture('weather_texture','weather-clouds.png')
  if state.weather_texture then imgui.SetCursorPos(position(480,25));imgui.Image(state.weather_texture,imgui.ImVec2(56,56),imgui.ImVec2(0,0),imgui.ImVec2(1,1)) end
  imgui.PushFont(font[3]);local weather_size=imgui.CalcTextSize(u8'Погода');imgui.SetCursorPos(position(508-weather_size.x/2,81));imgui.TextColored(imgui.ImVec4(0.94,0.94,0.96,1),u8'Погода');imgui.PopFont()
  if weather then open_site('https://yandex.ru/pogoda/14?lat=56.858745&lon=35.917421&utm_campaign=informer&utm_content=main_informer&utm_medium=web&utm_source=home') end
 end
 local function draw_search(font,bold)
  local google=state.search_engine=='google'
  if google then
   imgui.PushFont(bold[2]);local size=imgui.CalcTextSize('Google')
   imgui.SetCursorPos(imgui.ImVec2((840-size.x)/2,52));imgui.TextColored(imgui.ImVec4(0.97,0.97,0.98,1),'Google');imgui.PopFont()
  else draw_yandex_shortcuts(font,bold) end
  local x,y,w,h=google and 76 or 28,130,google and 688 or 784,52
  imgui.SetCursorPos(imgui.ImVec2(x,y));local pos=imgui.GetCursorScreenPos();local dl=imgui.GetWindowDrawList()
  local function point(a,b)return imgui.ImVec2(pos.x+a,pos.y+b)end
  local function color(r,g,b,a)return imgui.GetColorU32Vec4(imgui.ImVec4(r,g,b,a or 1))end
  local function capsule(l,t,width,height,fill,border)
   local radius=height/2
   for pass=1,(border and 2 or 1) do
    local r=radius-(pass-1)*.5
    dl:PathArcTo(point(l+radius,t+radius),r,math.pi*.5,math.pi*1.5,32)
    dl:PathArcTo(point(l+width-radius,t+radius),r,-math.pi*.5,math.pi*.5,32)
    if pass==1 then dl:PathFillConvex(fill) else dl:PathStroke(border,true,1) end
   end
  end
  capsule(0,0,w,h,google and color(0.20,0.21,0.24) or color(0.22,0.22,0.22),google and color(0.30,0.31,0.34))
  if google then
   dl:AddLine(point(19,26),point(33,26),color(0.88,0.89,0.92),2)
   dl:AddLine(point(26,19),point(26,33),color(0.88,0.89,0.92),2)
  else
   dl:AddCircleFilled(point(26,26),21,color(1,0.35,0.27),48)
   imgui.PushFont(bold[3]);local size=imgui.CalcTextSize(u8'Я')
   imgui.SetCursorPos(imgui.ImVec2(x+26-size.x/2,y+26-size.y/2));imgui.TextColored(imgui.ImVec4(1,1,1,1),u8'Я');imgui.PopFont()
  end
  if not state.query_buf then state.query_buf=ffi.new('char[2049]') end
  imgui.PushFont(google and (env.search_font or font[3]) or font[3])
  imgui.PushStyleColor(imgui.Col.FrameBg,imgui.ImVec4(0,0,0,0))
  imgui.PushStyleColor(imgui.Col.FrameBgHovered,imgui.ImVec4(0,0,0,0))
  imgui.PushStyleColor(imgui.Col.FrameBgActive,imgui.ImVec4(0,0,0,0))
  imgui.PushStyleColor(imgui.Col.Text,imgui.ImVec4(0.94,0.94,0.96,1))
  imgui.PushStyleVarVec2(imgui.StyleVar.FramePadding,imgui.ImVec2(0,7))
  imgui.PushStyleVarFloat(imgui.StyleVar.FrameBorderSize,0)
  imgui.SetCursorPos(imgui.ImVec2(x+56,y+10));imgui.PushItemWidth(w-190)
  local enter=imgui.InputText('##BrowserHomeSearch',state.query_buf,ffi.sizeof(state.query_buf),imgui.InputTextFlags.EnterReturnsTrue)
  local active=imgui.IsItemActive()
  imgui.PopItemWidth();imgui.PopStyleVar(2);imgui.PopStyleColor(4)
  if state.query_buf[0]==0 and not active then
   local placeholder=google and u8'Адрес или поиск в Google' or u8'Адрес или поиск в Яндексе';local size=imgui.CalcTextSize(placeholder)
   imgui.SetCursorPos(imgui.ImVec2(x+56,y+(h-size.y)/2));imgui.TextColored(imgui.ImVec4(0.60,0.61,0.64,1),placeholder)
  end
  imgui.PopFont()
  imgui.SetCursorPos(imgui.ImVec2(x+w-116,y+7))
  local clicked=imgui.InvisibleButton('##BrowserHomeGo',imgui.ImVec2(108,38));local hovered=imgui.IsItemHovered()
  capsule(w-116,7,108,38,hovered and color(0.39,0.50,0.98) or color(0.31,0.42,0.88))
  imgui.PushFont(font[3]);local label=u8'Перейти';local size=imgui.CalcTextSize(label)
  imgui.SetCursorPos(imgui.ImVec2(x+w-109+(76-size.x)/2,y+(h-size.y)/2));imgui.TextColored(imgui.ImVec4(1,1,1,1),label);imgui.PopFont()
  dl:AddLine(point(w-30,26),point(w-19,26),color(1,1,1),1.7)
  dl:AddLine(point(w-24,21),point(w-19,26),color(1,1,1),1.7)
  dl:AddLine(point(w-24,31),point(w-19,26),color(1,1,1),1.7)
  if enter or clicked then
   submit_address(ffi.string(state.query_buf))
  end
  local left=420-x-110
  local top=190-y
  imgui.SetCursorPos(imgui.ImVec2(310,190))
  local open=imgui.InvisibleButton('##shOpenBrowser',imgui.ImVec2(220,40))
  local over,down=imgui.IsItemHovered(),imgui.IsItemActive()
  local bg=down and color(.17,.23,.47) or over and color(.22,.29,.57) or color(.15,.18,.30)
  local edge=over and color(.52,.63,1) or color(.34,.43,.79)
  local ink=over and color(1,1,1) or color(.69,.77,1)
  capsule(left,top,220,40,bg,edge)
  imgui.PushFont(font[3])
  local title=u8'Открыть браузер'
  local extent=imgui.CalcTextSize(title)
  local cx=420-x-extent.x/2-5
  local cy=top+20
  dl:AddCircle(point(cx,cy),8,ink,32,1.5)
  dl:AddLine(point(cx-8,cy),point(cx+8,cy),ink,1.3)
  for side=-1,1,2 do
   local dx=side*3
   dl:AddLine(point(cx,cy-8),point(cx+dx,cy-4),ink,1.3)
   dl:AddLine(point(cx+dx,cy-4),point(cx+dx,cy+4),ink,1.3)
   dl:AddLine(point(cx+dx,cy+4),point(cx,cy+8),ink,1.3)
  end
  imgui.SetCursorPos(imgui.ImVec2(math.floor(434-extent.x/2),math.floor(210-extent.y/2)))
  imgui.TextColored(imgui.ImVec4(.96,.97,1,1),title)
  imgui.PopFont()
  return open
 end
 local function select_mode(mode)
  if mode~='embedded' and mode~='external' then return end
  if not preferences_save(state.search_engine,mode) then return end
  if state.pending_mode then state.pending_mode=mode
  elseif state.started then start(mode) else state.mode=mode end
 end
 local function toggle_input()
  if state.started and state.mode~='external' then command('toggle_input') end
 end
 local function draw_settings(cl,font,bold,offset)
  local y=110+(offset or 0)
  local function choice(x,label,selected)
   local clicked=gui.Button(u8(label),{x,y+50},{220,32})
   if selected then gui.FaText(x+196,y+59,env.check_icon,env.check_font,imgui.ImVec4(.30,.85,.38,1)) end
   return clicked
  end
  gui.DrawBox({16,y},{586,96},cl.tab,cl.line,7,15)
  gui.Text(26,y+11,'Поисковая система браузера',bold[1])
  if choice(83,'Яндекс',state.search_engine=='yandex') then select_search('yandex') end
  if choice(315,'Google',state.search_engine=='google') then select_search('google') end
  y=y+110
  local mode=state.pending_mode or state.mode
  gui.DrawBox({16,y},{586,96},cl.tab,cl.line,7,15)
  gui.Text(26,y+11,'Где открывать браузер',bold[1])
  if choice(83,'В игре',mode=='embedded') then select_mode('embedded') end
  if choice(315,'Отдельное окно',mode=='external') then select_mode('external') end
  if state.settings_message and os.clock()-(state.settings_message_at or 0)<4 then
   gui.fit(26,y+30,564,state.settings_message,font[3],cl.cardNote,nil,16)
  end
 end
 local function show_browser()
  if state.pending_mode then return end
  local running=state.started
  if not running then start(state.mode) end
  if not state.started then return end
  if state.minimized then minimize(false) end
  panel(nil)
  if not running and not command(first_action(),'') then return end
  if state.mode=='external' then command('focus') end
  if running and state.mode=='embedded' then env.hide_main()
  else state.dismiss_after_seq=state.seq end
 end
 local function draw(cl,font,bold_font)
  state.last_draw=os.clock()
  imgui.SetCursorPos(imgui.ImVec2(4,39))
  imgui.BeginChild('##StateHelperBrowser',imgui.ImVec2(840,369),false,imgui.WindowFlags.NoScrollbar+imgui.WindowFlags.NoScrollWithMouse)
  if state.editor then draw_editor(cl,font,bold_font)
  elseif state.setup or state.installing then draw_setup(font,bold_font)
  else
   if draw_search(font,bold_font) then show_browser() end
   local count=#state.sites
   local compact=count+1>5
   imgui.SetCursorPos(imgui.ImVec2(12,235))
   imgui.BeginChild('##BrowserSitesGrid',imgui.ImVec2(816,112),false,0)
   local grid=math.min(816,imgui.GetContentRegionAvail().x)
   local scroll=count>=10 and imgui.GetScrollY() or 0
   for i=1,count+1 do
    local columns=math.min(5,count+1-math.floor((i-1)/5)*5)
    local x=(grid-(columns*148+(columns-1)*12))/2+((i-1)%5)*160
    local y=compact and (1+math.floor((i-1)/5)*58) or 6
    if not compact or count<10 or (y+52>=scroll and y<=scroll+112) then
     tile(state.sites[i],i,x,y,font,bold_font,i==count+1,compact)
    end
   end
   if count>=10 then
    imgui.SetCursorPos(imgui.ImVec2(0,52+math.floor(count/5)*58))
    imgui.Dummy(imgui.ImVec2(1,1))
   end
   imgui.EndChild()
   local status=state.status.code
   local error_text=status and (status:find('error',1,true) or status=='connection_wait' or status=='blocked_url' or status=='download_blocked') and labels[status]
   local message=error_text or state.message
   if message~='' and message~='Файлы скачаны.' and message~='Браузер закрыт.' then gui.fit(22,350,795,message,font[2],cl.muted,nil,15) end
  end
  imgui.EndChild()
 end
 local function pointer(kind,x,y,delta,down,click_count)
  if not state.started or state.mode=='external' then return end
  local payload=json.encode({type=kind,x=x,y=y,delta=delta,down=down,click_count=click_count})
  if kind=='mouseMoved' then state.pending_move=payload;return end
  if state.pending_move and #state.queue<8 then command('pointer',state.pending_move) end
  state.pending_move=nil
  if not command('pointer',payload) then input_failed();return end
  state.input_wait_at=state.input_wait_at or os.clock()
 end
 return {show_browser=show_browser,plus_hit=plus_hit,save_rect=save_rect,suggest=suggest,action=action,menu_ui=menu_ui,tab_at=tab_at,minimize=minimize,direct=direct,select_search=select_search,install=install,chrome_press=chrome_press,submit_address=submit_address,pointer=pointer,draw=draw,draw_tabs=draw_tabs,draw_settings=draw_settings,poll=poll,close=close,toggle_input=toggle_input,open_site=open_site,select_mode=select_mode,state=state}
end
