#include <unistd.h>

/* Stand in for the daemon while the tests inspect /proc and deliver signals. */
int main(void) {
    for (;;) pause();
}
