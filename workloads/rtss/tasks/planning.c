#include "common/task.h"
int main(void) {
 const rtss_task task={
  .name="planning",
  .period_us=100000, .work_ticks=79219155,
  .reads={"preds","pose"}, .num_reads=2,
  .writes="plan"
 };
 return rtss_run(&task);
}
