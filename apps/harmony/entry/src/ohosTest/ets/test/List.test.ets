import orbitSmokeTest from './OrbitSmoke.test';
import orbitStatePr1Test from './OrbitStatePr1.test';
import orbitPr2Test from './OrbitPr2.test';
import orbitPr3Test from './OrbitPr3.test';
import orbitPr4Test from './OrbitPr4.test';
import orbitPr5Test from './OrbitPr5.test';
import orbitPr6Test from './OrbitPr6.test';
import orbitConversationAuditTest from './OrbitConversationAudit.test';
import orbitEffortSliderTest from './OrbitEffortSlider.test';
import modelPickerLogicTest from './ModelPickerLogic.test';

export default function testsuite(): void {
  orbitSmokeTest();
  orbitStatePr1Test();
  orbitPr2Test();
  orbitPr3Test();
  orbitPr4Test();
  orbitPr5Test();
  orbitPr6Test();
  orbitConversationAuditTest();
  orbitEffortSliderTest();
  modelPickerLogicTest();
}
