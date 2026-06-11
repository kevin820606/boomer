import os

import navigation
import screenshot
import config

import x11/xlib,
       x11/x,
       x11/xutil,
       x11/keysym,
       x11/cursorfont
import nimgl/[glfw, opengl]

proc glfwGetX11Display(): PDisplay {.importc: "glfwGetX11Display".}
proc glfwGetX11Window(window: GLFWWindow): Window {.importc: "glfwGetX11Window".}
import la
import strutils
import math
import options

type Shader = tuple[path, content: string]

proc readShader(file: string): Shader =
  when nimvm:
    result.path = file
    result.content = slurp result.path
  else:
    result.path = "src" / file
    result.content = readFile result.path

when defined(developer):
  var
    vertexShader = readShader "vert.glsl"
    fragmentShader = readShader "frag.glsl"

  proc reloadShader(shader: var Shader) =
    shader.content = readFile shader.path
else:
  const
    vertexShader = readShader "vert.glsl"
    fragmentShader = readShader "frag.glsl"

proc newShader(shader: Shader, kind: GLenum): GLuint =
  result = glCreateShader(kind)
  var shaderArray = allocCStringArray([shader.content])
  glShaderSource(result, 1, cast[ptr cstring](shaderArray), nil)
  glCompileShader(result)
  deallocCStringArray(shaderArray)

  var success: GLint
  var infoLog = newString(512).cstring
  glGetShaderiv(result, GL_COMPILE_STATUS, addr success)
  if not success.bool:
    glGetShaderInfoLog(result, 512, nil, infoLog)
    echo "------------------------------"
    echo "Error during shader compilation: ", shader.path, ". Log:"
    echo infoLog
    echo "------------------------------"

proc newShaderProgram(vertex, fragment: Shader): GLuint =
  result = glCreateProgram()

  var
    vertexShader = newShader(vertex, GL_VERTEX_SHADER)
    fragmentShader = newShader(fragment, GL_FRAGMENT_SHADER)

  glAttachShader(result, vertexShader)
  glAttachShader(result, fragmentShader)

  glLinkProgram(result)

  glDeleteShader(vertexShader)
  glDeleteShader(fragmentShader)

  var success: GLint
  var infoLog = newString(512).cstring
  glGetProgramiv(result, GL_LINK_STATUS, addr success)
  if not success.bool:
    glGetProgramInfoLog(result, 512, nil, infoLog)
    echo infoLog

  glUseProgram(result)

type Flashlight = object
  isEnabled: bool
  shadow: float32
  radius: float32
  deltaRadius: float32

const
  INITIAL_FL_DELTA_RADIUS = 250.0
  FL_DELTA_RADIUS_DECELERATION = 10.0

proc update(flashlight: var Flashlight, dt: float32) =
  if abs(flashlight.deltaRadius) > 1.0:
    flashlight.radius = max(0.0, flashlight.radius + flashlight.deltaRadius * dt)
    flashlight.deltaRadius -= flashlight.deltaRadius * FL_DELTA_RADIUS_DECELERATION * dt

  if flashlight.isEnabled:
    flashlight.shadow = min(flashlight.shadow + 6.0 * dt, 0.8)
  else:
    flashlight.shadow = max(flashlight.shadow - 6.0 * dt, 0.0)

proc draw(screenshot: PXImage, camera: Camera, shader, vao, texture: GLuint,
          windowSize: Vec2f, mouse: Mouse, flashlight: Flashlight, mirror: bool) =
  glClearColor(0.1, 0.1, 0.1, 1.0)
  glClear(GL_COLOR_BUFFER_BIT or GL_DEPTH_BUFFER_BIT)

  glUseProgram(shader)

  glUniform2f(glGetUniformLocation(shader, "cameraPos".cstring), camera.position[0], camera.position[1])
  glUniform1f(glGetUniformLocation(shader, "cameraScale".cstring), camera.scale)
  glUniform2f(glGetUniformLocation(shader, "screenshotSize".cstring),
              screenshot.width.float32,
              screenshot.height.float32)
  glUniform2f(glGetUniformLocation(shader, "windowSize".cstring),
              windowSize.x.float32,
              windowSize.y.float32)
  glUniform2f(glGetUniformLocation(shader, "cursorPos".cstring),
              mouse.curr.x.float32,
              mouse.curr.y.float32)
  glUniform1f(glGetUniformLocation(shader, "flShadow".cstring), flashlight.shadow)
  glUniform1f(glGetUniformLocation(shader, "flRadius".cstring), flashlight.radius)
  glUniform1i(glGetUniformLocation(shader, "mirror".cstring), if mirror: 1 else: 0)

  glBindVertexArray(vao)
  glDrawElements(GL_TRIANGLES, count = 6, GL_UNSIGNED_INT, indices = nil)

proc getCursorPosition(display: PDisplay): Vec2f =
  var root, child: Window
  var root_x, root_y, win_x, win_y: cint
  var mask: cuint
  discard XQueryPointer(
    display, DefaultRootWindow(display),
    addr root, addr child,
    addr root_x, addr root_y,
    addr winX, addr winY,
    addr mask);
  result.x = root_x.float32
  result.y = root_y.float32

proc selectWindow(display: PDisplay): Window =
  var cursor = XCreateFontCursor(display, XC_crosshair)
  defer: discard XFreeCursor(display, cursor)

  var root = DefaultRootWindow(display)
  discard XGrabPointer(display, root, 0,
                       ButtonMotionMask or
                       ButtonPressMask or
                       ButtonReleaseMask,
                       GrabModeAsync, GrabModeAsync,
                       root, cursor,
                       CurrentTime)
  defer: discard XUngrabPointer(display, CurrentTime)

  discard XGrabKeyboard(display, root, 0,
                        GrabModeAsync, GrabModeAsync,
                        CurrentTime)
  defer: discard XUngrabKeyboard(display, CurrentTime)

  var event: XEvent
  while true:
    discard XNextEvent(display, addr event)
    case event.theType
    of ButtonPress:
      return event.xbutton.subwindow
    of KeyPress:
      return root
    else:
      discard

  return root

proc xElevenErrorHandler(display: PDisplay, errorEvent: PXErrorEvent): cint{.cdecl.} =
  const CAPACITY = 256
  var errorMessage: array[CAPACITY, char]
  discard XGetErrorText(display, errorEvent.error_code.cint, cast[cstring](addr errorMessage), CAPACITY)
  echo "X ELEVEN ERROR: ", $(cast[cstring](addr errorMessage))


var
  g_config: Config
  g_configFile: string
  g_camera = Camera(scale: 1.0)
  g_mouse: Mouse
  g_flashlight = Flashlight(isEnabled: false, radius: 200.0)
  g_mirror = false
  g_screenshot: Screenshot

proc keyCallback(w: GLFWWindow, key: int32, scancode: int32, action: int32, mods: int32) {.cdecl.} =
  if action == GLFWPress or action == GLFWRepeat:
    proc scrollUp() =
      if (mods and GLFWModControl) > 0 and g_flashlight.isEnabled:
        g_flashlight.deltaRadius += INITIAL_FL_DELTA_RADIUS
      else:
        g_camera.deltaScale += g_config.scrollSpeed
        g_camera.scalePivot = g_mouse.curr
    proc scrollDown() =
      if (mods and GLFWModControl) > 0 and g_flashlight.isEnabled:
        g_flashlight.deltaRadius -= INITIAL_FL_DELTA_RADIUS
      else:
        g_camera.deltaScale -= g_config.scrollSpeed
        g_camera.scalePivot = g_mouse.curr

    case key
    of GLFWKey.Equal: scrollUp()
    of GLFWKey.Minus: scrollDown()
    of GLFWKey.K0:
      g_camera.scale = 1.0
      g_camera.deltaScale = 0.0
      g_camera.position = vec2(0.0'f32, 0.0)
      g_camera.velocity = vec2(0.0'f32, 0.0)
      g_mirror = false
    of GLFWKey.Q, GLFWKey.Escape:
      w.setWindowShouldClose(true)
    of GLFWKey.M:
      g_camera.position[0] += g_screenshot.image.width.float/g_camera.scale - 2*(g_mouse.curr[0]/g_camera.scale + g_camera.position[0])
      g_mirror = not g_mirror
    of GLFWKey.F:
      g_flashlight.isEnabled = not g_flashlight.isEnabled
    of GLFWKey.R:
      if g_configFile.len > 0 and fileExists(g_configFile):
        g_config = loadConfig(g_configFile)
    else: discard

proc scrollCallback(w: GLFWWindow, xoffset: float64, yoffset: float64) {.cdecl.} =
  if yoffset > 0:
    g_camera.deltaScale += g_config.scrollSpeed
    g_camera.scalePivot = g_mouse.curr
  elif yoffset < 0:
    g_camera.deltaScale -= g_config.scrollSpeed
    g_camera.scalePivot = g_mouse.curr


proc main() =
  let boomerDir = getConfigDir() / "boomer"
  g_configFile = boomerDir / "config"
  var windowed = false
  var delaySec = 0.0

  # TODO(#95): Make boomer optionally wait for some kind of event (for example, key press)
  block:
    proc versionQuit() =
      const hash = gorgeEx("git rev-parse HEAD")
      quit "boomer-$#" % [if hash.exitCode == 0: hash.output[0 .. 7] else: "unknown"]
    proc usageQuit() =
      quit """Usage: boomer [OPTIONS]
  -d, --delay <seconds: float>  delay execution of the program by provided <seconds>
  -h, --help                    show this help and exit
      --new-g_config [filepath]   generate a new default g_config at [filepath]
  -c, --g_config <filepath>       use g_config at <filepath>
  -V, --version                 show the current version and exit
  -w, --windowed                windowed mode instead of fullscreen"""
    var i = 1
    while i <= paramCount():
      let arg = paramStr(i)

      template asParam(paramVar: untyped, body: untyped) =
        if i + 1 > paramCount():
          echo "No value is provided for $#" % [arg]
          usageQuit()
        let paramVar = paramStr(i + 1)
        body
        i += 2

      template asFlag(body: untyped) =
        body
        i += 1

      template asOptionalParam(paramVar: untyped, body: untyped) =
        let paramVar = block:
          var resultVal = none(string)
          if i + 1 <= paramCount():
            let param = paramStr(i + 1)
            if len(param) > 0 and param[0] != '-':
              resultVal = some(param)
          resultVal
        body
        if paramVar.isNone:
          i += 1
        else:
          i += 2

      case arg
      of "-d", "--delay":
        asParam(delayParam):
          delaySec = parseFloat(delayParam)
      of "-w", "--windowed":
        asFlag():
          windowed = true
      of "-h", "--help":
        asFlag():
          usageQuit()
      of "-V", "--version":
        asFlag():
          versionQuit()
      of "--new-config":
        asOptionalParam(configName):
          let newConfigPath = configName.get(g_configFile)

          createDir(newConfigPath.splitFile.dir)
          if newConfigPath.fileExists:
            stdout.write("File ", newConfigPath, " already exists. Replace it? [yn] ")
            if stdin.readChar != 'y':
              quit "Disaster prevented"

          generateDefaultConfig(newConfigPath)
          quit "Generated g_config at $#" % [newConfigPath]
      of "-c", "--config":
        asParam(configParam):
          g_configFile = configParam
      else:
        echo "Unknown flag `$#`" % [arg]
        usageQuit()
  sleep(floor(delaySec * 1000).int)

  g_config = defaultConfig

  if fileExists g_configFile:
    g_config = loadConfig(g_configFile)
  else:
    stderr.writeLine g_configFile & " doesn't exist. Using default values. "

  echo "Using config: ", g_config

  assert glfwInit()
  glfwWindowHint(GLFWDecorated, GLFW_FALSE)
  glfwWindowHint(GLFWFloating, GLFW_TRUE)
  if not windowed:
    # Fullscreen-like borderless window
    let monitor = glfwGetPrimaryMonitor()
    let mode = getVideoMode(monitor)
    glfwWindowHint(GLFWRedBits, mode.redBits)
    glfwWindowHint(GLFWGreenBits, mode.greenBits)
    glfwWindowHint(GLFWBlueBits, mode.blueBits)
    glfwWindowHint(GLFWRefreshRate, mode.refreshRate)

  # Create window
  let monitor = glfwGetPrimaryMonitor()
  let mode = getVideoMode(monitor)
  var rate = mode.refreshRate
  if rate == 0: rate = 60

  var w, h: int32
  if windowed:
    w = 800
    h = 600
  else:
    w = mode.width
    h = mode.height

  let win = glfwCreateWindow(w, h, "boomer", nil, nil)
  if win == nil: quit "Failed to create GLFW window"
  
  win.makeContextCurrent()
  assert glInit()

  let display: PDisplay = glfwGetX11Display()
  let trackingWindow: Window = glfwGetX11Window(win)

  g_screenshot = newScreenshot(display, DefaultRootWindow(display))
  defer: g_screenshot.destroy(display)

  var shaderProgram = newShaderProgram(vertexShader, fragmentShader)

  let sw = g_screenshot.image.width.float32
  let sh = g_screenshot.image.height.float32
  var
    vao, vbo, ebo: GLuint
    vertices_foo = [
      [GLfloat    sw,     0, 1.0, 1.0],
      [GLfloat    sw,    sh, 1.0, 0.0],
      [GLfloat    0,     sh, 0.0, 0.0],
      [GLfloat    0,     0, 0.0, 1.0]
    ]
    indices = [GLuint(0), 1, 3,
                      1,  2, 3]

  glGenVertexArrays(1, addr vao)
  glGenBuffers(1, addr vbo)
  glGenBuffers(1, addr ebo)
  defer:
    glDeleteVertexArrays(1, addr vao)
    glDeleteBuffers(1, addr vbo)
    glDeleteBuffers(1, addr ebo)

  glBindVertexArray(vao)
  glBindBuffer(GL_ARRAY_BUFFER, vbo)
  glBufferData(GL_ARRAY_BUFFER, size = GLsizeiptr(sizeof(vertices_foo)), addr vertices_foo, GL_STATIC_DRAW)
  glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, ebo)
  glBufferData(GL_ELEMENT_ARRAY_BUFFER, size = GLsizeiptr(sizeof(indices)), addr indices, GL_STATIC_DRAW)

  var stride = GLsizei(vertices_foo[0].len * sizeof(GLfloat))
  glVertexAttribPointer(0, 2, EGL_FLOAT, false, stride, cast[pointer](0))
  glEnableVertexAttribArray(0)
  glVertexAttribPointer(1, 2, EGL_FLOAT, false, stride, cast[pointer](2 * sizeof(GLfloat)))
  glEnableVertexAttribArray(1)

  var texture = 0.GLuint
  glGenTextures(1, addr texture)
  glActiveTexture(GL_TEXTURE0)
  glBindTexture(GL_TEXTURE_2D, texture)

  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB.GLint, g_screenshot.image.width, g_screenshot.image.height, 0, GL_BGRA, GL_UNSIGNED_BYTE, g_screenshot.image.data)
  glGenerateMipmap(GL_TEXTURE_2D)
  glUniform1i(glGetUniformLocation(shaderProgram, "tex".cstring), 0)
  glEnable(GL_TEXTURE_2D)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST.GLint)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST.GLint)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_BORDER.GLint)
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_BORDER.GLint)

  var quitting = false

  var mx, my: float64
  win.getCursorPos(addr mx, addr my)
  g_mouse.curr = vec2(mx.float32, my.float32)
  g_mouse.prev = g_mouse.curr

  let dt = 1.0 / rate.float

  discard win.setKeyCallback(keyCallback)
  discard win.setScrollCallback(scrollCallback)

  while not win.windowShouldClose():
    var ww, hh: int32
    win.getWindowSize(addr ww, addr hh)
    glViewport(0, 0, ww, hh)

    win.getCursorPos(addr mx, addr my)
    g_mouse.curr = vec2(mx.float32, my.float32)
    
    let btnState = win.getMouseButton(GLFWMouseButton.Button1)
    if btnState == GLFWPress:
      if not g_mouse.drag:
        g_mouse.prev = g_mouse.curr
      g_mouse.drag = true
      g_camera.velocity = vec2(0.0, 0.0)
    else:
      g_mouse.drag = false

    if g_mouse.drag:
      let delta = world(g_camera, g_mouse.prev) - world(g_camera, g_mouse.curr)
      g_camera.position += delta
      g_camera.velocity = delta * rate.float
    g_mouse.prev = g_mouse.curr

    glfwPollEvents()

    g_camera.update(g_config, dt, g_mouse, g_screenshot.image, vec2(ww.float32, hh.float32))
    g_flashlight.update(dt)

    g_screenshot.image.draw(g_camera, shaderProgram, vao, texture, vec2(ww.float32, hh.float32), g_mouse, g_flashlight, g_mirror)

    win.swapBuffers()


main()
