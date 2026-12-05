TARGET = WXVoipRing
SRC    = src/WXVoipRing.m
CC     = clang
CFLAGS = -target arm64-apple-ios13.0 -fobjc-arc -fno-objc-arc \
         -O2 -Wall -Wno-unused-function -Wno-unused-variable \
         -isysroot $(SDK)
LDFLAGS = -fuse-ld=lld -dynamiclib \
          -framework Foundation -framework UIKit \
          -lobjc -lsqlite3 \
          -install_name @rpath/WXVoipRing.dylib

all: $(TARGET).dylib

$(TARGET).dylib: $(SRC)
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

clean:
	rm -f $(TARGET).dylib
