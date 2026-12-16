#include "common/task.h"
int main(void) {
 const rtss_task task={
  .name="localization",
  .period_us=100000, .work_ticks=7618012,
  .reads={0}, .num_reads=0,
  .writes="pose"
 };
 return rtss_run(&task);
}
