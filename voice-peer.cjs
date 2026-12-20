// Send generated silence. Only open the speaker while hear.py has muted ears.
const { ipcRenderer } = require('electron')
const send = (event, fields) => ipcRenderer.send('voice', { event, ...fields })
const pc = new RTCPeerConnection()
const ctx = new AudioContext()
const silent = ctx.createMediaStreamDestination()
const zero = ctx.createConstantSource()
zero.offset.value = 0
zero.connect(silent)
zero.start()
pc.addTrack(silent.stream.getAudioTracks()[0], silent.stream)
const channel = pc.createDataChannel('oai-events')
channel.onopen = () => send('ready')
const meter = ctx.createAnalyser()
const gate = ctx.createGain()
gate.gain.value = 0
meter.connect(gate).connect(ctx.destination)
pc.ontrack = ({ track }) => {
  const stream = new MediaStream([track])
  // Chromium needs a media element to pull the remote track into Web Audio.
  const audio = new Audio()
  audio.srcObject = stream
  audio.muted = true
  audio.play()
  window.receiver = audio
  ctx.createMediaStreamSource(stream).connect(meter)
}

let timer
ipcRenderer.on('command', async (_, msg) => {
  if (msg.answer) {
    await pc.setRemoteDescription({ type: 'answer', sdp: msg.answer })
  } else if (msg.mute) {
    gate.gain.value = 0
  } else if (msg.play) {
    await ctx.resume()
    const samples = new Float32Array(meter.fftSize)
    let last = 0
    const start = performance.now()
    gate.gain.value = 1
    timer = setInterval(() => {
      meter.getFloatTimeDomainData(samples)
      const now = performance.now()
      if (samples.some(x => Math.abs(x) > 0.004)) {
        if (!last) send('audio', { onset: Date.now() / 1000 })
        last = now
      }
      if ((last && now - last > 950) || now - start > 18000 || (!last && now - start > 8000)) {
        gate.gain.value = 0
        clearInterval(timer)
        send(last ? 'quiet' : 'timeout')
      }
    }, 20)
    send('armed')
  }
})

async function offer () {
  await pc.setLocalDescription(await pc.createOffer())
  if (pc.iceGatheringState !== 'complete') {
    await new Promise(resolve => {
      pc.onicegatheringstatechange = () => {
        if (pc.iceGatheringState === 'complete') resolve()
      }
      setTimeout(resolve, 3000)
    })
  }
  send('offer', { sdp: pc.localDescription.sdp })
}
offer().catch(() => send('error'))
