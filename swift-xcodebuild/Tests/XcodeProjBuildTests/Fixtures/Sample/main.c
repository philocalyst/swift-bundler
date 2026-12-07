#include <stdio.h>
#include "util.h"

int synced_answer(void);
int nested_answer(void);

int main(void) {
  printf("%d%c\n", synced_answer() + nested_answer(), utilities_punctuation());
  return 0;
}
