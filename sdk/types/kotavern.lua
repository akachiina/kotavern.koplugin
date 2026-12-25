---@meta
-- Optional Lua Language Server annotations. Never require this at runtime.
-- The reference in extensions/API.md defines behavior and version guarantees.

---@class KOTavernMessage
---@field id string
---@field role string
---@field content string
---@field name? string
---@field speaker_id? string
---@field swipe_id? integer
---@field swipes? string[]
---@field display_text? string
---@field extra? table

---@class KOTavernActor
---@field id string
---@field role string
---@field name string
---@field portrait? string
---@field persona_id? string
---@field active? boolean
---@field muted? boolean
---@field card? table
---@field persona? table

---@class KOTavernStatus
---@field path? string
---@field mode? string
---@field count integer
---@field generating boolean
---@field generation_id? integer
---@field generation_kind? string
---@field group? string
---@field owner? string
---@field session_id? string
---@field profile? string

---@class KOTavernCommand
---@field id string
---@field label string
---@field enabled boolean
---@field reason? string

---@class KOTavernConnection
---@field id? string
---@field name? string
---@field provider? string
---@field model_id? string
---@field streaming? boolean
---@field supports_tools boolean
---@field tools_enabled boolean

---@class KOTavernGenerationEvent
---@field path? string
---@field generation_id integer
---@field kind string
---@field message_id? string
---@field swipe_id? integer
---@field speaker_id? string
---@field text? string
---@field status? string

---@class KOTavernToolContext
---@field path? string
---@field mode? string
---@field generation_id? integer
---@field kind? string
---@field speaker_id? string

---@class KOTavernTask
---@field id integer
---@field name string
---@field status '"queued"'|'"running"'|'"done"'|'"failed"'|'"cancelled"'
---@field result? string
---@field error? string

---@class KOTavernRequest
---@field messages table[]
---@field name? string
---@field connection_id? string
---@field opts? {max_tokens: integer}
---@field indicator? string Localized single-line status in the originating chat while queued or running.
---@field urgent? boolean
---@field on_done? fun(content:string)
---@field on_error? fun(reason:string)
---@field on_cancel? fun(task:KOTavernTask)

---@class KOTavernResource
---@field id string
---@field name string
---@field source '"data"'|'"package"'
---@field kind '"file"'|'"directory"'
---@field size? integer
---@field path? string

---@class KOTavernImportFile
---@field id string Final relative file ID.
---@field path string Temporary readable path, valid only during validation.

---@class KOTavernImport
---@field validate? fun(files:KOTavernImportFile[]):boolean,string?
---@field id? string
---@field directory? string
---@field archive? boolean
---@field overwrite? boolean
---@field on_done fun(entry:KOTavernResource?,err:string?)

---@class KOTavernImageInfo
---@field width integer
---@field height integer
---@field bytes integer

---@class KOTavernPainter
---@field w number
---@field h number
---@field rect fun(x:number,y:number,w:number,h:number,color:string)
---@field frame fun(x:number,y:number,w:number,h:number,color:string)
---@field text fun(text:string,x:number,y:number,w:number,role?:string,align?:string)
---@field paragraph fun(text:string,x:number,y:number,w:number,h:number,role?:string): {w:number,h:number}
---@field measure fun(text:string,width:number,role?:string): {lines:integer,line_height:number,height:number}?,string?
---@field paginate fun(text:string,width:number,height:number,role?:string): string[]?,string?
---@field image fun(path:string,x:number,y:number,w:number,h:number,opts?:{fit?:string,align_x?:number,align_y?:number}): boolean,string?
---@field overlay fun(x:number,y:number,w:number,h:number,color:string,opacity:number): boolean,string?
---@field tap fun(x:number,y:number,w:number,h:number,callback:fun(),id?:string)
---@field button fun(label:string,x:number,y:number,w:number,h:number,callback:fun(),primary?:boolean)

---@class KOTavernCanvasSpec
---@field paint fun(p:KOTavernPainter)
---@field swipe? fun(direction:string):boolean
---@field back? fun():boolean

---@class KOTavernSheetAction
---@field label string
---@field sublabel? string
---@field value? string
---@field icon? string
---@field checked? boolean
---@field toggle? boolean
---@field enabled? boolean
---@field danger? boolean
---@field chevron? boolean
---@field header? boolean
---@field on_tap? fun()

---@class KOTavernUI
---@field page fun(spec:table): table
---@field text fun(text:string): table
---@field hero fun(value:any,caption:any): table
---@field tabs fun(spec:table): table
---@field choices fun(spec:table): table
---@field row fun(spec:table): table
---@field toggle_row fun(title:string,ref:table): table
---@field button fun(label:string,on_tap:fun()): table
---@field primary fun(label:string,on_tap:fun()): table
---@field canvas fun(spec:KOTavernCanvasSpec): table
---@field collection fun(spec:{items:any[],render:fun(item:any,index:integer):table,key?:string,columns?:integer,min_width?:integer,item_height?:integer}):table
---@field input fun(title:string,value:string,hint:string,ok_label:string,on_done:fun(text:string),multiline?:boolean,options?:{context?:string}):boolean?,string?
---@field read fun(spec:{title:string,text:string,actions?:{label:string,on_tap:fun()}[]}):boolean,string?
---@field number fun(spec:table)
---@field sheet fun(spec:{title?:string,text?:string,header?:table,quick?:table[],actions?:KOTavernSheetAction[],on_close?:fun()}):boolean?,string?
---@field confirm fun(spec:table)
---@field toast fun(text:string,seconds?:number)
---@field reload fun()
---@field repaint fun(): boolean
---@field back fun()
---@field pick_file fun(on_done:fun(path:string)):boolean
---@field image_info fun(path:string, decode?:boolean): KOTavernImageInfo?,string?

---@class KOTavernChatStore
---@field get fun(key:string,default?:any,path?:string):any
---@field set fun(key:string,value:any,path?:string):boolean,string?

---@class KOTavernStoreRef
---@field get fun():any
---@field set fun(value:any):boolean,string?

---@class KOTavernStore
---@field get fun(key:string,default?:any): any
---@field set fun(key:string,value:any): boolean,string?
---@field all fun():table
---@field ref fun(key:string,default?:any): KOTavernStoreRef
---@field chat KOTavernChatStore

---@alias KOTavernUpdateMessages fun(messages:KOTavernMessage[],header:table):boolean?

---@class KOTavernChat
---@field path fun():string?
---@field count fun():integer
---@field messages fun(first?:integer,limit?:integer,options?:{display?:boolean}):KOTavernMessage[]
---@field message fun(id:string):KOTavernMessage?
---@field display_text fun(id:string):string?,string?
---@field character fun():table?
---@field portrait fun():string?
---@field participant fun(id:string):KOTavernActor?
---@field participants fun():KOTavernActor[]
---@field status fun():KOTavernStatus
---@field commands fun(message_id?:string):KOTavernCommand[]
---@field run fun(command:string,options?:{message_id?:string,path?:string}):boolean,string?
---@field connection fun():table?
---@field choose_connection fun()
---@field preset fun():table?
---@field metadata fun(key?:string,path?:string):any
---@field set_metadata fun(key:string,value:any,path?:string):boolean,string?
---@field message_data fun(id:string,key:string):any
---@field set_message_data fun(id:string,key:string,value:any):boolean,string?
---@field swipe_extra fun(message:KOTavernMessage,index:integer):table?
---@field update_messages fun(fn:KOTavernUpdateMessages,path?:string):boolean,string?
---@field update_message_extra fun(id:string,fn:fun(extra:table):boolean?):boolean,string?
---@field draft fun(path?:string):string
---@field set_draft fun(text?:string,path?:string,expected?:string):boolean,string?
---@field send fun(text:string):boolean,string?
---@field refresh fun()

---@class KOTavernScreen
---@field id string
---@field title string
---@field where? string[]
---@field order? number
---@field chrome? '"standard"'|'"immersive"'
---@field book_overlay? boolean
---@field translate_title? boolean
---@field build fun(ctx:{path?:string,params?:table}):table

---@class KOTavernMode
---@field id string
---@field title string
---@field order? number
---@field translate_title? boolean
---@field open fun(path:string)
---@field changed? fun(path:string,options:table)
---@field close? fun(path:string,reason:string)
---@field forget? fun(path:string?)

---@class KOTavernTool
---@field name string
---@field description string
---@field parameters table
---@field available? fun(ctx:KOTavernToolContext):boolean
---@field run fun(args:table,ctx:KOTavernToolContext):string

---@class KOTavernResources
---@field list fun(prefix?:string,source?:string):KOTavernResource[]?,string?
---@field path fun(id:string,source?:string):string?,string?
---@field import fun(spec:KOTavernImport):boolean,string?
---@field remove fun(id:string):boolean,string?

---@class KOTavernConnections
---@field list fun():KOTavernConnection[]
---@field current fun():KOTavernConnection?

---@alias KOTavernEventCallback fun(event:table)
---@class KOTavernEvents
---@field on fun(name:string,fn:KOTavernEventCallback):boolean,string?
---@field list fun():string[]

---@alias KOTavernHookCallback fun(ctx:table,value:any):any
---@class KOTavernHooks
---@field add fun(name:string,fn:KOTavernHookCallback,opts?:{priority?:number}):boolean,string?
---@field list fun():string[]

---@class KOTavernAction
---@field id string
---@field label string
---@field where string[]
---@field run fun(ctx:table)
---@field available? fun(ctx:table):boolean
---@field icon? string
---@field section? string
---@field order? number
---@field translate_label? boolean

---@class KOTavernActions
---@field add fun(spec:KOTavernAction):string?,string?
---@field places fun():string[]

---@class KOTavernMenuItem
---@field id string
---@field label? string
---@field value? string
---@field icon? string

---@class KOTavernMenuSection
---@field id string
---@field label? string
---@field items KOTavernMenuItem[]

---@class KOTavernMenu
---@field quick KOTavernMenuItem[]
---@field sections KOTavernMenuSection[]

---@class KOTavernMenus
---@field register fun(spec:{id:string,where:"chat_menu",scope?:"owned"|"chat",profile?:string,order?:number,build:fun(ctx:table,menu:KOTavernMenu):KOTavernMenu?}):string?,string?

---@class KOTavernScreens
---@field register fun(spec:KOTavernScreen):string?,string?
---@field open fun(id:string,params?:table):boolean,string?
---@field places fun():string[]

---@class KOTavernModes
---@field register fun(spec:KOTavernMode):string
---@field current fun():string?
---@field list fun():table[]
---@field select fun(id:string):boolean,string?

---@class KOTavernTools
---@field register fun(spec:KOTavernTool):string

---@class KOTavernMacros
---@field add fun(name:string,fn:fun(...):string)

---@class KOTavernServices
---@field provide fun(name:string,version:number,service:table)
---@field require fun(name:string,version:number):table?

---@class KOTavernProviderSpec: table
---@field id string
---@field title string
---@field translate_title? boolean
---@field base_url? string
---@field supports_tools? boolean

---@class KOTavernProviders
---@field register fun(spec:KOTavernProviderSpec)

---@alias KOTavernThemeDraw fun(context:table)
---@class KOTavernThemes
---@field register fun(spec:table)
---@field defaults fun(kind:string):table
---@field grid fun(spec:table):KOTavernThemeDraw
---@field surface fun(kind:string,spec:table):KOTavernThemeDraw
---@field invalidate fun()

---@class KOTavernSession
---@field id string
---@field session_id string
---@field owner string
---@field profile string
---@field title string
---@field connection_id? string

---@class KOTavernSessions
---@field register fun(spec:{id:string,title:string,instructions:string|fun(ctx:KOTavernSession):string,shared_with?:string[]}):string?,string?
---@field create fun(spec:{profile:string,title:string,connection_id?:string,initial_message?:string}):KOTavernSession?,string?
---@field list fun(profile?:string):KOTavernSession[],string?
---@field open fun(id:string):boolean,string?
---@field close fun():boolean,string?
---@field current fun():KOTavernSession?
---@field delete fun(id:string):boolean,string?
---@field get_data fun(id:string,key:string,default?:any):any,string?
---@field set_data fun(id:string,key:string,value:any):boolean,string?

---@class KOTavernLibraryRecord
---@field id string
---@field name string
---@field revision string
---@field data table

---@class KOTavernLibrary
---@field open fun(kind:"characters"|"personas"|"lorebooks",id:string,action?:"view"|"edit"|"export"):boolean?,string? Opens a native flow; not proof of a completed write. Check api.has("library.personas.export") for Persona export. Book supports export, not native view/edit.
---@field list fun(kind:"characters"|"lorebooks"|"personas"):{id:string,name:string}[]?,string?
---@field read fun(kind:"characters"|"lorebooks"|"personas",id:string):KOTavernLibraryRecord?,string?
---@field create fun(kind:"characters"|"lorebooks"|"personas",data:table):KOTavernLibraryRecord?,string?
---@field update fun(kind:"characters"|"lorebooks"|"personas",id:string,patch:table,expected_revision:string):KOTavernLibraryRecord?,string?

---@class KOTavernJSON
---@field decode fun(text:string):table?,string?
---@field encode fun(value:table):string?,string?
---@field null any

---@class KOTavernAPI
---@field id string
---@field version integer
---@field has fun(feature:string):boolean
---@field features fun():string[]
---@field log fun(text:string)
---@field asset fun(relative_path:string):string?
---@field load fun(module_name:string):any,string?
---@field language fun():string
---@field t fun(msgid:string):string
---@field defer fun(fn:fun()):boolean,string?
---@field migrate fun(fn:fun(previous_version:integer)):boolean,string?
---@field store KOTavernStore
---@field chat KOTavernChat
---@field sessions KOTavernSessions
---@field library KOTavernLibrary
---@field json KOTavernJSON
---@field ui KOTavernUI
---@field resources KOTavernResources
---@field connections KOTavernConnections
---@field events KOTavernEvents
---@field hooks KOTavernHooks
---@field generate fun(spec:KOTavernRequest):KOTavernTask?,string?
---@field cancel fun(task:KOTavernTask):boolean
---@field busy fun():boolean
---@field actions KOTavernActions
---@field menus KOTavernMenus
---@field screens KOTavernScreens
---@field modes KOTavernModes
---@field tools KOTavernTools
---@field macros KOTavernMacros
---@field services KOTavernServices
---@field providers KOTavernProviders
---@field themes KOTavernThemes
