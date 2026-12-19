// Hidden, disposable WebRTC peer. No access to Wilco tools or Codex sign-in.
const { app, BrowserWindow, ipcMain } = require('electron')
const path = require('node:path')
const readline = require('node:readline')
const profile = process.argv.at(-1)
app.setPath('userData', profile)
app.setPath('sessionData', profile)
app.setAppLogsPath(profile)
app.setPath('crashDumps', profile)
app.commandLine.appendSwitch('autoplay-policy', 'no-user-gesture-required')
app.dock?.hide()
let win
app.whenReady().then(() => {
  win = new BrowserWindow({ show: false, webPreferences: {
    backgroundThrottling: false, sandbox: true, preload: path.join(__dirname, 'voice-peer.cjs')
  } })
  win.webContents.session.setPermissionRequestHandler((_, __, done) => done(false))
  ipcMain.on('voice', (_, msg) => console.log(JSON.stringify(msg)))
  const input = readline.createInterface({ input: process.stdin })
  input.on('line', line => win.webContents.send('command', JSON.parse(line)))
  input.on('close', () => app.quit())
  win.loadURL('data:text/html,<title>Wilco voice</title>')
})
