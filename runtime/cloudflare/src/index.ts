import { createWorker } from "../.rutilus/worker";
import helloAppRb from "../../../examples/hello/app.rb?raw";

export default createWorker({
  appSource: helloAppRb,
  appFilename: "examples/hello/app.rb",
});
