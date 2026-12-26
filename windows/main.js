const {app,BrowserWindow}=require('electron');
function create(){const w=new BrowserWindow({width:980,height:820,backgroundColor:'#071022',webPreferences:{webviewTag:true,contextIsolation:true}});w.setMenuBarVisibility(false);w.loadFile('index.html');}
app.whenReady().then(create);
app.on('window-all-closed',()=>app.quit());
