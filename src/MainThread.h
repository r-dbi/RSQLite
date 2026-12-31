#ifndef RSQLITE_MAINTHREAD_H
#define RSQLITE_MAINTHREAD_H

// Whether the calling thread is R's main thread,
// which loads the package, see init_main_thread() in SqliteArrowStream.cpp.
// Only R's main thread may call R's API.
// Another thread may read an Arrow stream of a result,
// as arrow's scanner or Acero do:
// the code of such a read checks this before it calls R.
bool on_main_thread();

// For the tests: pauses a read on another thread,
// see result_set_pause_after_rows() in result.cpp
void pause_for_tests();
// For the tests: see result.cpp
void join_stream_thread_for_tests();

#endif  // RSQLITE_MAINTHREAD_H
