WHISPER ?= ../../whisper.cpp
SRC     := asr-sidecar.mm
OUT     := build/asr-sidecar

CXX      := clang++
CXXFLAGS := -std=c++17 -O2 -fobjc-arc -I$(WHISPER)/include -I$(WHISPER)/ggml/include

STATIC := \
	$(WHISPER)/build/src/libwhisper.a \
	$(WHISPER)/build/ggml/src/libggml.a \
	$(WHISPER)/build/ggml/src/libggml-base.a \
	$(WHISPER)/build/ggml/src/libggml-cpu.a \
	$(WHISPER)/build/ggml/src/ggml-blas/libggml-blas.a \
	$(WHISPER)/build/ggml/src/ggml-metal/libggml-metal.a

FRAMEWORKS := -framework Foundation -framework AVFoundation -framework CoreAudio \
              -framework AudioToolbox -framework Accelerate -framework Metal -framework MetalKit

all: $(OUT)

$(OUT): $(SRC)
	@mkdir -p build
	$(CXX) $(CXXFLAGS) $(SRC) $(STATIC) $(FRAMEWORKS) -o $(OUT)
	@echo "ok: $(OUT)"

clean:
	rm -rf build

.PHONY: all clean
