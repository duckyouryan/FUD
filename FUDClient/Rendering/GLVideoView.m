#import "GLVideoView.h"
#import "FileLogger.h"
#import "Utils/Compat.h"
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>
#import <QuartzCore/QuartzCore.h>

static const char *kVertexShaderSrc =
    "attribute vec4 a_position;\n"
    "attribute vec2 a_texCoord;\n"
    "varying vec2 v_texCoord;\n"
    "void main() {\n"
    "  gl_Position = a_position;\n"
    "  v_texCoord = a_texCoord;\n"
    "}\n";

// NV12: plane 1 is Cb in LUMINANCE, Cr in ALPHA. BT.601, video range.
static const char *kFragmentShaderSrc =
    "precision mediump float;\n"
    "varying vec2 v_texCoord;\n"
    "uniform sampler2D s_y;\n"
    "uniform sampler2D s_uv;\n"
    "void main() {\n"
    "  float y = texture2D(s_y, v_texCoord).r;\n"
    "  float u = texture2D(s_uv, v_texCoord).r - 0.5;\n"
    "  float v = texture2D(s_uv, v_texCoord).a - 0.5;\n"
    "  y = 1.16438356 * (y - 0.0625);\n"
    "  gl_FragColor = vec4(y + 1.59602678 * v,\n"
    "                      y - 0.39176229 * u - 0.81296765 * v,\n"
    "                      y + 2.01723214 * u,\n"
    "                      1.0);\n"
    "}\n";

@implementation GLVideoView {
  EAGLContext *_context;
  CVOpenGLESTextureCacheRef _textureCache;
  GLuint _program;
  GLuint _framebuffer;
  GLuint _renderbuffer;
  GLint _drawableWidth;
  GLint _drawableHeight;
  NSLock *_glLock;
  BOOL _loggedFirstFrame;

  // Rendering is serialized here, OFF the VideoToolbox callback thread:
  // -[EAGLContext presentRenderbuffer:] blocks until the next vsync on old
  // iOS, and doing that on VT's callback thread stalls its delivery queue,
  // which shows up on the server as "decoder busy 99%".
  dispatch_queue_t _renderQueue;
  int _pending;       // frames queued, not yet rendered (under _glLock)
  int _dropped;       // frames skipped because the queue was full
  CFAbsoluteTime _presentTotal;  // instrumenting present cost, 1s window
  CFAbsoluteTime _presentWindowStart;
}

+ (Class)layerClass {
  return [CAEAGLLayer class];
}

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    _glLock = [NSLock new];
    _renderQueue = dispatch_queue_create("gl.render", DISPATCH_QUEUE_SERIAL);
    _presentWindowStart = CFAbsoluteTimeGetCurrent();

    CAEAGLLayer *eaglLayer = (CAEAGLLayer *)self.layer;
    eaglLayer.opaque = YES;
    eaglLayer.drawableProperties = @{
      kEAGLDrawablePropertyRetainedBacking : @NO,
      kEAGLDrawablePropertyColorFormat : kEAGLColorFormatRGBA8
    };
    self.contentScaleFactor = [UIScreen mainScreen].scale;

    _context = [[EAGLContext alloc]
        initWithAPI:kEAGLRenderingAPIOpenGLES2];
    if (!_context) {
      FLOG(@"[GL] Failed to create ES2 context");
      return self;
    }

    [_glLock lock];
    [self _makeContextCurrent];
    _program = [self _buildProgram];
    CVReturn cvret = CVOpenGLESTextureCacheCreate(
        kCFAllocatorDefault, NULL, _context, NULL, &_textureCache);
    if (cvret != kCVReturnSuccess) {
      FLOG(@"[GL] CVOpenGLESTextureCacheCreate failed: %d", (int)cvret);
      _textureCache = NULL;
    }
    glGenFramebuffers(1, &_framebuffer);
    glGenRenderbuffers(1, &_renderbuffer);
    [_glLock unlock];
  }
  return self;
}

- (void)dealloc {
  [_glLock lock];
  if ([EAGLContext currentContext] == _context) {
    if (_framebuffer) glDeleteFramebuffers(1, &_framebuffer);
    if (_renderbuffer) glDeleteRenderbuffers(1, &_renderbuffer);
    if (_program) glDeleteProgram(_program);
    [EAGLContext setCurrentContext:nil];
  }
  [_glLock unlock];
  if (_textureCache) CFRelease(_textureCache);
  FUDDispatchRelease(_renderQueue);
}

- (void)_makeContextCurrent {
  if ([EAGLContext currentContext] != _context)
    [EAGLContext setCurrentContext:_context];
}

- (void)layoutSubviews {
  [super layoutSubviews];
  [_glLock lock];
  [self _makeContextCurrent];
  glBindRenderbuffer(GL_RENDERBUFFER, _renderbuffer);
  [_context renderbufferStorage:GL_RENDERBUFFER fromDrawable:(CAEAGLLayer *)self.layer];
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH,
                               &_drawableWidth);
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT,
                               &_drawableHeight);
  glBindFramebuffer(GL_FRAMEBUFFER, _framebuffer);
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                            GL_RENDERBUFFER, _renderbuffer);
  [_glLock unlock];
}

- (GLuint)_compileShader:(GLenum)type source:(const char *)source {
  GLuint shader = glCreateShader(type);
  glShaderSource(shader, 1, &source, NULL);
  glCompileShader(shader);
  GLint ok = GL_FALSE;
  glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
  if (!ok) {
    char log[256];
    glGetShaderInfoLog(shader, sizeof(log), NULL, log);
    FLOG(@"[GL] Shader compile failed: %s", log);
    glDeleteShader(shader);
    return 0;
  }
  return shader;
}

- (GLuint)_buildProgram {
  GLuint vs = [self _compileShader:GL_VERTEX_SHADER source:kVertexShaderSrc];
  GLuint fs = [self _compileShader:GL_FRAGMENT_SHADER source:kFragmentShaderSrc];
  if (!vs || !fs) return 0;

  GLuint program = glCreateProgram();
  glAttachShader(program, vs);
  glAttachShader(program, fs);
  glBindAttribLocation(program, 0, "a_position");
  glBindAttribLocation(program, 1, "a_texCoord");
  glLinkProgram(program);
  glDeleteShader(vs);
  glDeleteShader(fs);

  GLint ok = GL_FALSE;
  glGetProgramiv(program, GL_LINK_STATUS, &ok);
  if (!ok) {
    char log[256];
    glGetProgramInfoLog(program, sizeof(log), NULL, log);
    FLOG(@"[GL] Program link failed: %s", log);
    glDeleteProgram(program);
    return 0;
  }

  glUseProgram(program);
  glUniform1i(glGetUniformLocation(program, "s_y"), 0);
  glUniform1i(glGetUniformLocation(program, "s_uv"), 1);
  return program;
}

- (CVOpenGLESTextureRef)_textureForPlane:(CVPixelBufferRef)pixelBuffer
                                   plane:(size_t)plane
                                  format:(GLenum)format {
  size_t width = CVPixelBufferGetWidthOfPlane(pixelBuffer, plane);
  size_t height = CVPixelBufferGetHeightOfPlane(pixelBuffer, plane);
  CVOpenGLESTextureRef texture = NULL;
  CVReturn ret = CVOpenGLESTextureCacheCreateTextureFromImage(
      kCFAllocatorDefault, _textureCache, pixelBuffer, NULL, GL_TEXTURE_2D,
      format, (GLsizei)width, (GLsizei)height, format, GL_UNSIGNED_BYTE,
      plane, &texture);
  if (ret != kCVReturnSuccess || !texture) return NULL;
  return texture;
}

- (void)displayPixelBuffer:(CVPixelBufferRef)pixelBuffer {
  if (!pixelBuffer || !_textureCache || !_program) return;

  // Hand the frame to the render queue and return immediately. At most 2
  // frames wait: more means the GPU is behind, and piling them up just adds
  // latency - dropping is what the VideoToolbox path does under load too.
  [_glLock lock];
  int pending = _pending;
  if (pending < 2) _pending = pending + 1;
  [_glLock unlock];
  if (pending >= 2) {
    [_glLock lock];
    _dropped++;
    [_glLock unlock];
    return;
  }

  CVBufferRetain(pixelBuffer);
  dispatch_async(_renderQueue, ^{
    [self _renderOnQueue:pixelBuffer];
    CVBufferRelease(pixelBuffer);
    [_glLock lock];
    self->_pending--;
    [self _instrumentWindowLocked];
    [_glLock unlock];
  });
}

- (void)_renderOnQueue:(CVPixelBufferRef)pixelBuffer {
  [_glLock lock];
  [self _makeContextCurrent];

  if (_drawableWidth == 0 || _drawableHeight == 0) {
    [_glLock unlock];
    return;
  }

  CVOpenGLESTextureRef texY = [self _textureForPlane:pixelBuffer
                                               plane:0
                                              format:GL_LUMINANCE];
  CVOpenGLESTextureRef texUV = [self _textureForPlane:pixelBuffer
                                                plane:1
                                               format:GL_LUMINANCE_ALPHA];
  if (!texY || !texUV) {
    if (texY) CFRelease(texY);
    if (texUV) CFRelease(texUV);
    [_glLock unlock];
    return;
  }

  size_t videoW = CVPixelBufferGetWidth(pixelBuffer);
  size_t videoH = CVPixelBufferGetHeight(pixelBuffer);

  // Aspect-fit the frame into the drawable (letterbox), matching
  // AVSampleBufferDisplayLayer's ResizeAspect gravity.
  float scale = MIN((float)_drawableWidth / videoW,
                    (float)_drawableHeight / videoH);
  float w = videoW * scale / _drawableWidth;   // in clip space halves
  float h = videoH * scale / _drawableHeight;

  // V is flipped: GL texture origin is bottom-left, UIKit top-left.
  const GLfloat vertices[] = {-w, -h, w, -h, -w, h, w, h};
  const GLfloat texCoords[] = {0, 1, 1, 1, 0, 0, 1, 0};

  glBindFramebuffer(GL_FRAMEBUFFER, _framebuffer);
  glViewport(0, 0, _drawableWidth, _drawableHeight);
  glClearColor(0, 0, 0, 1);
  glClear(GL_COLOR_BUFFER_BIT);

  glUseProgram(_program);
  glActiveTexture(GL_TEXTURE0);
  glBindTexture(CVOpenGLESTextureGetTarget(texY),
                CVOpenGLESTextureGetName(texY));
  glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);

  glActiveTexture(GL_TEXTURE1);
  glBindTexture(CVOpenGLESTextureGetTarget(texUV),
                CVOpenGLESTextureGetName(texUV));
  glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameterf(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);

  glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, vertices);
  glEnableVertexAttribArray(0);
  glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 0, texCoords);
  glEnableVertexAttribArray(1);

  glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);

  glBindRenderbuffer(GL_RENDERBUFFER, _renderbuffer);
  CFAbsoluteTime presentStart = CFAbsoluteTimeGetCurrent();
  [_context presentRenderbuffer:GL_RENDERBUFFER];
  _presentTotal += CFAbsoluteTimeGetCurrent() - presentStart;

  CFRelease(texY);
  CFRelease(texUV);
  CVOpenGLESTextureCacheFlush(_textureCache, 0);

  if (!_loggedFirstFrame) {
    _loggedFirstFrame = YES;
    FLOG(@"[GL] First frame presented (%zux%zu -> %dx%d)", videoW, videoH,
         (int)_drawableWidth, (int)_drawableHeight);
  }

  [_glLock unlock];
}

// Called under _glLock after each frame. Once a second, reports how much of
// the wall time went into presentRenderbuffer: (vsync-blocked) and how many
// frames were dropped because the render queue was full.
- (void)_instrumentWindowLocked {
  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  double elapsed = now - _presentWindowStart;
  if (elapsed < 1.0) return;
  if (_presentTotal > 0.5 || _dropped > 0) {
    FLOG(@"[GL] present %.1fms/s, dropped %d", _presentTotal * 1000.0,
         _dropped);
  }
  _presentTotal = 0;
  _dropped = 0;
  _presentWindowStart = now;
}

- (void)clear {
  [_glLock lock];
  [self _makeContextCurrent];
  if (_drawableWidth > 0) {
    glBindFramebuffer(GL_FRAMEBUFFER, _framebuffer);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glBindRenderbuffer(GL_RENDERBUFFER, _renderbuffer);
    [_context presentRenderbuffer:GL_RENDERBUFFER];
  }
  [_glLock unlock];
}

@end
